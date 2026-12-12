defmodule ThistleTea.Game.Core.AI.EventAI do
  @moduledoc """
  vmangos-style EventAI engine: evaluates a creature's `AIEvent` list and runs
  the firing events' action scripts through the script interpreter. Timed
  events (timers, HP/mana thresholds, range, friendly HP) are evaluated from
  `tick/3` on the creature's behavior-tree ticks with a one-second cadence;
  edge events (aggro, spawned, death, evade, kill, spell hit, leave combat,
  reached home, scripted map event) fire from the owning process at those
  moments. Events carrying a resolved condition tree are gated through the
  condition evaluator before their repeat timers are consumed, per vmangos
  ordering. Because a failing gate leaves its timer due, `specialize/1` folds
  each condition against the spawn's fixed facts when the creature is built:
  an event whose gate can never pass for this spawn is dropped instead of
  being re-checked every second, and a gate that always passes is removed.
  Per-event enable/cooldown
  state and the script-controlled phase live on the blackboard: non-repeatable
  events disable until the next combat entry, event timers re-roll from their
  repeat params, and out-of-combat timers re-initialize on evade, matching
  vmangos `CreatureEventAI` reset semantics. Result-checked events wait for
  their asynchronous actions and re-enable immediately when one terminates,
  retrying on the next eligible tick or edge; every other event may fire
  again while earlier actions are still out, so a burst of edges each runs.
  Each action group still runs independently of earlier failures.
  An idle creature ticks only for its out-of-combat timers and friendly
  missing-buff polls; out-of-combat line-of-sight events wait for a unit to
  announce itself within `ooc_los_radius/3`, as vmangos evaluates them from
  MoveInLineOfSight, and gate each unit in sight on the event's condition
  with that unit as the target, so the nearest unit that passes fires it.
  """
  alias ThistleTea.Game.Core.AI.AIEvent
  alias ThistleTea.Game.Core.AI.BT.Blackboard
  alias ThistleTea.Game.Core.AI.BT.Blackboard.EventAI, as: EventAIMemory
  alias ThistleTea.Game.Core.AI.BT.Combat, as: CombatBT
  alias ThistleTea.Game.Core.AI.BT.Context
  alias ThistleTea.Game.Core.AI.BT.Context.Perception
  alias ThistleTea.Game.Core.AI.BT.Context.Random
  alias ThistleTea.Game.Core.AI.BT.Mob.Spells, as: MobSpells
  alias ThistleTea.Game.Core.AI.BT.Navigation
  alias ThistleTea.Game.Core.AI.CreatureSpell
  alias ThistleTea.Game.Core.AI.Script
  alias ThistleTea.Game.Core.Aura, as: AuraCore
  alias ThistleTea.Game.Core.Combat.Engagement.Tap
  alias ThistleTea.Game.Core.Combat.Hostility
  alias ThistleTea.Game.Core.Condition, as: ConditionEvaluator
  alias ThistleTea.Game.Core.Condition.EntityContext
  alias ThistleTea.Game.Core.Creature.CreatureFlags
  alias ThistleTea.Game.Core.Effects
  alias ThistleTea.Game.Core.Entity
  alias ThistleTea.Game.Core.Entity.Component.Internal
  alias ThistleTea.Game.Core.Entity.Component.Internal.Creature
  alias ThistleTea.Game.Core.Entity.Component.Internal.Loot
  alias ThistleTea.Game.Core.Entity.Component.Internal.Pet
  alias ThistleTea.Game.Core.Entity.Component.Unit
  alias ThistleTea.Game.Core.Entity.Mob
  alias ThistleTea.Game.Core.Guid
  alias ThistleTea.Game.Core.Pet.SummonEvent
  alias ThistleTea.Game.Core.WorldRef

  @tick_ms 1_000
  @friendly_hp_default_radius 30.0
  @unconditional_events [
    :aggro,
    :spawned,
    :death,
    :evade,
    :leave_combat,
    :hit_by_spell,
    :reached_home,
    :receive_emote,
    :spell_hit_target,
    :script_event,
    :group_member_died,
    :summoned_unit,
    :summoned_just_died,
    :summoned_just_despawn,
    :movement_inform
  ]

  def tick_ms, do: @tick_ms

  def events(%{internal: %Internal{pet: %Pet{possessed?: true}}}), do: []
  def events(%{internal: %Internal{pet: %Pet{kind: kind}}}) when kind in [:charmed, :possessed], do: []

  def events(%{internal: %Internal{creature: %Creature{ai_events: events}, pet: pet}}) when is_list(events) do
    if player_controlled_pet?(pet), do: [], else: events
  end

  def events(_state), do: []

  def specialize(
        %Mob{internal: %Internal{creature: %Creature{ai_events: [_ | _] = events} = creature} = internal} = mob
      ) do
    context = EntityContext.static(mob)
    events = Enum.flat_map(events, &specialize_event(&1, context))
    %{mob | internal: %{internal | creature: %{creature | ai_events: events}}}
  end

  def specialize(mob), do: mob

  defp specialize_event(%AIEvent{condition: nil} = event, _context), do: [event]

  defp specialize_event(%AIEvent{condition: condition} = event, context) do
    case ConditionEvaluator.specialize(context, condition) do
      :met -> [%{event | condition: nil}]
      :unmet -> []
      residual -> [%{event | condition: residual}]
    end
  end

  defp player_controlled_pet?(%Pet{kind: kind, owner_guid: owner}) when kind in [:hunter, :summon] do
    is_integer(owner) and Guid.entity_type(owner) == :player
  end

  defp player_controlled_pet?(_pet), do: false

  def with_blackboard(%{internal: %Internal{}} = state, fun) when is_function(fun, 2) do
    blackboard = Blackboard.ensure(state.internal.blackboard)
    {state, blackboard} = fun.(state, blackboard)
    %{state | internal: %{state.internal | blackboard: blackboard}}
  end

  def has_events?(state), do: events(state) != []

  def observation_radius(state) do
    state
    |> events()
    |> Enum.reduce(0.0, fn %AIEvent{} = event, radius ->
      max(radius, max(event_observation_radius(event), actions_observation_radius(event)))
    end)
  end

  def game_object_observation_radius(state) do
    state
    |> events()
    |> Enum.flat_map(fn %AIEvent{actions: actions} -> List.flatten(actions) end)
    |> Script.game_object_observation_radius()
  end

  def script_target_requests(state) do
    state
    |> events()
    |> Enum.flat_map(fn %AIEvent{actions: actions} -> List.flatten(actions) end)
    |> Script.target_requests()
  end

  def random_point_requests(state) do
    state
    |> events()
    |> Enum.flat_map(fn %AIEvent{actions: actions} -> List.flatten(actions) end)
    |> Script.random_point_requests()
  end

  def conditions(state) do
    state
    |> events()
    |> Enum.flat_map(fn %AIEvent{condition: condition, actions: actions} ->
      [condition | actions |> List.flatten() |> Script.conditions()]
    end)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  defp event_observation_radius(%AIEvent{event_type: :friendly_hp, param2: radius})
       when is_number(radius) and radius > 0 do
    radius / 1
  end

  defp event_observation_radius(%AIEvent{event_type: :friendly_hp}), do: @friendly_hp_default_radius

  defp event_observation_radius(%AIEvent{event_type: event_type, param2: radius})
       when event_type in [:friendly_is_cc, :friendly_missing_buff] and is_number(radius) and radius > 0 do
    radius / 1
  end

  defp event_observation_radius(%AIEvent{event_type: :ooc_los, param2: radius}) when is_number(radius) and radius > 0 do
    radius / 1
  end

  defp event_observation_radius(%AIEvent{}), do: 0.0

  defp actions_observation_radius(%AIEvent{actions: actions}) when is_list(actions) do
    actions
    |> List.flatten()
    |> Script.observation_radius()
  end

  defp actions_observation_radius(%AIEvent{}), do: 0.0

  def tick(state, %Blackboard{} = blackboard, now) when is_integer(now) do
    tick(state, blackboard, now, Context.new(now))
  end

  def tick(state, %Blackboard{} = blackboard, now, %Context{} = context) when is_integer(now) do
    events = events(state)

    if events == [] do
      {state, blackboard}
    else
      blackboard =
        blackboard
        |> ensure_init(events, now, context)
        |> advance_timer_clock(state, events, now)

      if Blackboard.ready_for?(blackboard, :next_eventai_at, now) do
        blackboard = Blackboard.put_next_at(blackboard, :next_eventai_at, @tick_ms, now)
        fire_matching(state, blackboard, events, &AIEvent.timed?/1, nil, now, context)
      else
        {state, blackboard}
      end
    end
  end

  defp advance_timer_clock(%Blackboard{event_ai: event_ai} = blackboard, state, events, now) do
    elapsed = max(now - (event_ai.last_timer_update_at || now), 0)

    timers =
      if AuraCore.has_aura?(state, :mod_stun) do
        shift_paused_timers(events, event_ai.timers, elapsed)
      else
        event_ai.timers
      end

    %{blackboard | event_ai: %{event_ai | timers: timers, last_timer_update_at: now}}
  end

  defp shift_paused_timers(events, timers, elapsed) do
    events
    |> Enum.with_index()
    |> Enum.reduce(timers, fn {event, index}, timers ->
      if event.pause_while_stunned? and is_integer(timers[index]),
        do: Map.update!(timers, index, &(&1 + elapsed)),
        else: timers
    end)
  end

  def enter_combat(state, %Blackboard{} = blackboard, enemy_guid, now) when is_integer(now) do
    enter_combat(state, blackboard, enemy_guid, now, Context.new(now))
  end

  def enter_combat(state, %Blackboard{} = blackboard, enemy_guid, now, %Context{} = context) when is_integer(now) do
    state = enqueue_instance_event(state, :aggro)
    events = events(state)

    if events == [] do
      {state, blackboard}
    else
      blackboard =
        blackboard
        |> ensure_init(events, now, context)
        |> reset_for_combat(events, now, context)

      fire_matching(state, blackboard, events, &(&1.event_type == :aggro), enemy_guid, now, context)
    end
  end

  def on_spawned(state, %Blackboard{} = blackboard, now) do
    on_spawned(state, blackboard, now, Context.new(now))
  end

  def on_spawned(state, %Blackboard{} = blackboard, now, %Context{} = context) do
    state |> enqueue_instance_event(:spawned) |> fire_edges(blackboard, :spawned, nil, now, context)
  end

  def on_death(state, %Blackboard{} = blackboard, killer_guid, now) do
    on_death(state, blackboard, killer_guid, now, Context.new(now))
  end

  def on_death(state, %Blackboard{} = blackboard, killer_guid, now, %Context{} = context) do
    state
    |> enqueue_instance_event(:death, raid_killer(state, killer_guid, context))
    |> fire_edges(blackboard, :death, killer_guid, now, context)
  end

  def on_kill(state, %Blackboard{} = blackboard, victim_guid, now) do
    on_kill(state, blackboard, victim_guid, now, Context.new(now))
  end

  def on_kill(state, %Blackboard{} = blackboard, victim_guid, now, %Context{} = context) do
    fire_edges(state, blackboard, :kill, victim_guid, now, context)
  end

  def on_leave_combat(state, %Blackboard{} = blackboard, now) do
    on_leave_combat(state, blackboard, now, Context.new(now))
  end

  def on_leave_combat(state, %Blackboard{} = blackboard, now, %Context{} = context) do
    fire_edges(state, blackboard, :leave_combat, nil, now, context)
  end

  def on_evade(state, %Blackboard{} = blackboard, now) do
    on_evade(state, blackboard, now, Context.new(now))
  end

  def on_evade(state, %Blackboard{} = blackboard, now, %Context{} = context) do
    state = enqueue_instance_event(state, :evade)
    blackboard = %{blackboard | event_ai: %{blackboard.event_ai | pending: %{}}}
    {state, blackboard} = fire_edges(state, blackboard, :evade, nil, now, context)
    {state, reset_ooc(blackboard, events(state), now, context)}
  end

  defp enqueue_instance_event(state, event, bind_player \\ nil)

  defp enqueue_instance_event(
         %Mob{
           object: %{guid: creature_guid, entry: creature_entry},
           internal: %Internal{
             world: %WorldRef{instance_id: instance_id} = world,
             creature: %Creature{db_guid: db_guid}
           }
         } = state,
         event,
         bind_player
       )
       when is_integer(instance_id) do
    effect = Effects.instance_creature_event(world, creature_guid, creature_entry, event, db_guid)
    Effects.enqueue(state, %{effect | bind_player: bind_player})
  end

  defp enqueue_instance_event(state, _event, _bind_player), do: state

  defp raid_killer(state, killer, context) when is_integer(killer) do
    actor = Perception.actor(context.perception, killer)
    player = raid_killer_guid(state, killer, actor)

    if CreatureFlags.locks_raid?(state) and is_integer(player) and player > 0 and Guid.entity_type(player) == :player,
      do: player
  end

  defp raid_killer(_state, _killer, _context), do: nil

  defp raid_killer_guid(
         %Mob{object: %{guid: guid}, internal: %{loot: %Loot{tapped_by: %Tap{player: player}}}},
         guid,
         _actor
       ), do: player

  defp raid_killer_guid(_state, _killer, %{owner_guid: owner}) when is_integer(owner) and owner > 0, do: owner
  defp raid_killer_guid(_state, killer, _actor), do: killer

  def on_reached_home(state, %Blackboard{} = blackboard, now) do
    on_reached_home(state, blackboard, now, Context.new(now))
  end

  def on_reached_home(state, %Blackboard{} = blackboard, now, %Context{} = context) do
    fire_edges(state, blackboard, :reached_home, nil, now, context)
  end

  def on_spell_hit(state, %Blackboard{} = blackboard, caster_guid, spell_id, now) do
    on_spell_hit(state, blackboard, caster_guid, spell_id, now, Context.new(now))
  end

  def on_spell_hit(state, %Blackboard{} = blackboard, caster_guid, spell_id, now, %Context{} = context) do
    on_spell_hit(state, blackboard, caster_guid, spell_id, -1, now, context)
  end

  def on_spell_hit(state, %Blackboard{} = blackboard, caster_guid, spell_id, school_mask, now, %Context{} = context) do
    matcher = fn %AIEvent{} = event ->
      event.event_type == :hit_by_spell and event.param1 in [0, spell_id] and
        (event.param2 in [0, -1] or Bitwise.band(event.param2, school_mask) != 0)
    end

    fire_edges(state, blackboard, matcher, caster_guid, now, context)
  end

  def on_receive_emote(state, %Blackboard{} = blackboard, player_guid, emote_id, now, %Context{} = context) do
    matcher = fn %AIEvent{} = event ->
      event.event_type == :receive_emote and event.param1 == emote_id
    end

    fire_edges(state, blackboard, matcher, player_guid, now, context)
  end

  def on_spell_hit_target(
        state,
        %Blackboard{} = blackboard,
        target_guid,
        spell_id,
        school_mask,
        now,
        %Context{} = context
      ) do
    matcher = fn %AIEvent{} = event ->
      event.event_type == :spell_hit_target and event.param1 in [0, spell_id] and
        (event.param2 in [0, -1] or Bitwise.band(event.param2, school_mask) != 0)
    end

    fire_edges(state, blackboard, matcher, target_guid, now, context)
  end

  def on_script_event(state, %Blackboard{} = blackboard, event_id, data, now, %Context{} = context) do
    on_script_event(state, blackboard, event_id, data, nil, now, context)
  end

  def on_script_event(state, %Blackboard{} = blackboard, event_id, data, invoker_guid, now, %Context{} = context) do
    matcher = fn %AIEvent{} = event ->
      event.event_type == :script_event and event.param1 == event_id and event.param2 == data
    end

    fire_edges(state, blackboard, matcher, invoker_guid, now, context)
  end

  def on_group_member_died(state, %Blackboard{} = blackboard, guid, entry, leader?, %Context{now: now} = context) do
    matcher = fn %AIEvent{} = event ->
      event.event_type == :group_member_died and event.param1 in [0, entry] and event.param2 != 0 == leader?
    end

    fire_edges(state, blackboard, matcher, guid, now, context)
  end

  def on_summon_event(state, %Blackboard{} = blackboard, %SummonEvent{} = summon, %Context{now: now} = context) do
    matcher = fn %AIEvent{} = event ->
      event.event_type == summon.event and event.param1 == summon.entry
    end

    fire_edges(state, blackboard, matcher, summon.observation.guid, now, context)
  end

  def on_movement_inform(state, %Blackboard{} = blackboard, motion_type, point_id, %Context{now: now} = context) do
    matcher = fn %AIEvent{} = event ->
      event.event_type == :movement_inform and event.param1 == motion_type and event.param2 == point_id
    end

    if Entity.dead?(state),
      do: {state, blackboard},
      else: fire_edges(state, blackboard, matcher, nil, now, context)
  end

  def ooc_los_radius(state, %Blackboard{} = blackboard, now) when is_integer(now) do
    if in_combat?(state) or Entity.dead?(state) do
      0.0
    else
      state
      |> events()
      |> Enum.with_index()
      |> Enum.filter(fn {event, index} ->
        event.event_type == :ooc_los and enabled?(blackboard, index) and due?(blackboard, index, now) and
          AIEvent.phase_allows?(event, blackboard.event_ai.phase)
      end)
      |> Enum.map(fn {event, _index} -> event_observation_radius(event) end)
      |> Enum.max(fn -> 0.0 end)
    end
  end

  def ooc_timer_delay(state, %Blackboard{} = blackboard, now) when is_integer(now) do
    events = events(state)

    delays =
      events
      |> Enum.with_index()
      |> Enum.filter(fn {event, index} ->
        event.event_type in [:timer_ooc, :friendly_missing_buff] and enabled?(blackboard, index)
      end)
      |> Enum.flat_map(fn {event, index} -> ooc_delay(event, timer_at(blackboard, index), now) end)

    case delays do
      [] -> nil
      delays -> delays |> Enum.min() |> max(Blackboard.delay_until(blackboard, :next_eventai_at, now)) |> max(1)
    end
  end

  defp ooc_delay(_event, ready_at, now) when is_integer(ready_at), do: [max(ready_at - now, 0)]
  defp ooc_delay(%AIEvent{event_type: :friendly_missing_buff}, nil, _now), do: [@tick_ms]
  defp ooc_delay(_event, _ready_at, _now), do: []

  defp fire_edges(state, %Blackboard{} = blackboard, matcher, invoker_guid, now, %Context{} = context) do
    events = events(state)

    if events == [] do
      {state, blackboard}
    else
      blackboard = ensure_init(blackboard, events, now, context)
      fire_matching(state, blackboard, events, edge_matcher(matcher), invoker_guid, now, context)
    end
  end

  defp edge_matcher(matcher) when is_function(matcher, 1), do: matcher
  defp edge_matcher(event_type) when is_atom(event_type), do: &(&1.event_type == event_type)

  defp fire_matching(state, blackboard, events, matcher, invoker_guid, now, %Context{} = context) do
    events
    |> Enum.with_index()
    |> Enum.filter(fn {event, _index} -> matcher.(event) end)
    |> Enum.reduce({state, blackboard}, fn {event, index}, {state, blackboard} ->
      try_fire(state, blackboard, event, index, invoker_guid, now, context)
    end)
  end

  defp try_fire(state, %Blackboard{} = blackboard, %AIEvent{} = event, index, invoker_guid, now, %Context{} = context) do
    with true <- enabled?(blackboard, index),
         true <- due?(blackboard, index, now),
         true <- AIEvent.phase_allows?(event, blackboard.event_ai.phase),
         true <- casting_allows?(state, event),
         true <- control_allows?(state, event),
         true <- victim_allows?(state, event, context),
         true <- event.event_type == :ooc_los or condition_met?(state, event.condition, invoker_guid, context),
         {:ok, invoker_guid} <- satisfy(state, event, invoker_guid, context) do
      blackboard =
        blackboard
        |> update_repeat_timer(event, index, now, context)
        |> maybe_disable(event, index)

      if chance_passes?(event, context.random) do
        run_actions(state, blackboard, event, index, invoker_guid, context)
      else
        {state, blackboard}
      end
    else
      _ -> {state, blackboard}
    end
  end

  defp retry_failed_event(blackboard, %AIEvent{check_result?: true}, index, now, true) do
    blackboard |> enable(index) |> put_timer(index, now)
  end

  defp retry_failed_event(blackboard, _event, _index, _now, _failed?), do: blackboard

  defp condition_met?(_state, nil, _invoker_guid, _context), do: true

  defp condition_met?(state, condition, invoker_guid, context) do
    target_guid = invoker_guid || victim(state)

    state
    |> EntityContext.build(context, target_guid)
    |> ConditionEvaluator.evaluate(condition)
    |> Kernel.==(:met)
  end

  defp run_actions(state, %Blackboard{} = blackboard, %AIEvent{} = event, index, invoker_guid, %Context{} = context) do
    actions = select_actions(event, context.random)
    target_guid = invoker_guid || victim(state)
    token = blackboard.event_ai.sequence + 1
    blackboard = %{blackboard | event_ai: %{blackboard.event_ai | sequence: token}}
    pending = %EventAIMemory.Actions{token: token, event_id: event.id, checked?: event.check_result?}

    {state, blackboard, pending} =
      Enum.reduce(actions, {state, blackboard, pending}, fn steps, {state, blackboard, pending} ->
        {state, blackboard, status} =
          Script.execute_steps_with_status(state, blackboard, steps, target_guid, context, {:event_ai, index, token})

        pending =
          case status do
            {:pending, id} -> %{pending | runs: MapSet.put(pending.runs, id)}
            :terminated -> %{pending | failed?: true}
            :continue -> pending
          end

        {state, blackboard, pending}
      end)

    {state, finish_actions(blackboard, event, index, pending, context.now)}
  end

  defp select_actions(%AIEvent{actions: []}, _random), do: []
  defp select_actions(%AIEvent{random_action?: true, actions: actions}, random), do: [Random.choice(random, actions)]
  defp select_actions(%AIEvent{actions: actions}, _random), do: actions

  def complete_script(state, blackboard, %Effects.ScriptCompleted{completion: {:event_ai, index, token}} = effect, now) do
    case {Map.get(blackboard.event_ai.pending, {index, token}), Enum.at(events(state), index)} do
      {%EventAIMemory.Actions{token: ^token, event_id: event_id} = pending, %AIEvent{id: event_id} = event} ->
        if MapSet.member?(pending.runs, effect.run_id) do
          pending = %{
            pending
            | runs: MapSet.delete(pending.runs, effect.run_id),
              failed?: pending.failed? or effect.status == :terminated
          }

          {state, finish_actions(blackboard, event, index, pending, now)}
        else
          {state, blackboard}
        end

      _stale ->
        {state, blackboard}
    end
  end

  defp finish_actions(blackboard, event, index, pending, now) do
    key = {index, pending.token}

    if MapSet.size(pending.runs) == 0 do
      blackboard = %{
        blackboard
        | event_ai: %{blackboard.event_ai | pending: Map.delete(blackboard.event_ai.pending, key)}
      }

      retry_failed_event(blackboard, event, index, now, pending.failed?)
    else
      %{blackboard | event_ai: %{blackboard.event_ai | pending: Map.put(blackboard.event_ai.pending, key, pending)}}
    end
  end

  defp satisfy(state, %AIEvent{event_type: :timer_in_combat}, invoker_guid, %Context{}) do
    if in_combat?(state), do: {:ok, invoker_guid}, else: :skip
  end

  defp satisfy(state, %AIEvent{event_type: :timer_ooc}, invoker_guid, %Context{}) do
    if in_combat?(state), do: :skip, else: {:ok, invoker_guid}
  end

  defp satisfy(state, %AIEvent{event_type: :hp} = event, invoker_guid, %Context{}) do
    if in_combat?(state) and pct_within?(Entity.health_pct(state), event) do
      {:ok, invoker_guid}
    else
      :skip
    end
  end

  defp satisfy(state, %AIEvent{event_type: :mana} = event, invoker_guid, %Context{}) do
    if in_combat?(state) and pct_within?(mana_pct(state), event) do
      {:ok, invoker_guid}
    else
      :skip
    end
  end

  defp satisfy(state, %AIEvent{event_type: :target_hp} = event, invoker_guid, %Context{perception: perception}) do
    with true <- in_combat?(state),
         target when is_integer(target) <- victim(state),
         %{health_pct: pct} when is_number(pct) <- Perception.metadata(perception, target),
         true <- pct_within?(pct, event) do
      {:ok, invoker_guid}
    else
      _ -> :skip
    end
  end

  defp satisfy(state, %AIEvent{event_type: :target_casting}, invoker_guid, %Context{perception: perception}) do
    with true <- in_combat?(state),
         target when is_integer(target) <- victim(state),
         true <- Perception.casting?(perception, target) do
      {:ok, invoker_guid}
    else
      _ -> :skip
    end
  end

  defp satisfy(state, %AIEvent{event_type: :target_mana} = event, invoker_guid, %Context{perception: perception}) do
    with true <- in_combat?(state),
         target when is_integer(target) <- victim(state),
         %{mana_pct: pct} when is_number(pct) <- Perception.metadata(perception, target),
         true <- pct_within?(pct, event) do
      {:ok, invoker_guid}
    else
      _ -> :skip
    end
  end

  defp satisfy(state, %AIEvent{event_type: :range} = event, invoker_guid, %Context{perception: perception}) do
    with true <- in_combat?(state),
         target when is_integer(target) <- victim(state),
         distance when is_number(distance) <- Perception.distance(perception, target),
         true <- distance >= event.param1 and distance <= event.param2 do
      {:ok, invoker_guid}
    else
      _ -> :skip
    end
  end

  defp satisfy(state, %AIEvent{event_type: :ooc_los} = event, _invoker_guid, %Context{} = context) do
    with false <- in_combat?(state),
         guid when is_integer(guid) <- find_ooc_los_unit(state, event, context) do
      {:ok, guid}
    else
      _ -> :skip
    end
  end

  defp satisfy(state, %AIEvent{event_type: :friendly_hp} = event, _invoker_guid, %Context{} = context) do
    with true <- in_combat?(state),
         friendly_guid when is_integer(friendly_guid) <- find_injured_friendly(state, event, context) do
      {:ok, friendly_guid}
    else
      _ -> :skip
    end
  end

  defp satisfy(state, %AIEvent{event_type: :friendly_is_cc} = event, _invoker_guid, %Context{} = context) do
    if in_combat?(state) do
      case find_friendly(state, event.param2, context, &Map.get(&1, :crowd_controlled?, false)) do
        guid when is_integer(guid) -> {:ok, guid}
        _missing -> :skip
      end
    else
      :skip
    end
  end

  defp satisfy(state, %AIEvent{event_type: :friendly_missing_buff} = event, _invoker_guid, %Context{} = context) do
    missing_buff? = fn metadata -> metadata |> Map.get(:aura_stacks, %{}) |> Map.get(event.param1, 0) == 0 end

    case find_friendly(state, event.param2, context, missing_buff?) do
      guid when is_integer(guid) -> {:ok, guid}
      _missing -> :skip
    end
  end

  defp satisfy(state, %AIEvent{event_type: :aura} = event, invoker_guid, %Context{}) do
    if in_combat?(state) and aura_stacks(state, event.param1) >= event.param2,
      do: {:ok, invoker_guid},
      else: :skip
  end

  defp satisfy(state, %AIEvent{event_type: :missing_aura} = event, invoker_guid, %Context{}) do
    if in_combat?(state) and aura_stacks(state, event.param1) < event.param2,
      do: {:ok, invoker_guid},
      else: :skip
  end

  defp satisfy(state, %AIEvent{event_type: :target_aura} = event, invoker_guid, %Context{perception: perception}) do
    with true <- in_combat?(state),
         target when is_integer(target) <- victim(state),
         stacks when is_integer(stacks) <- perceived_aura_stacks(perception, target, event.param1),
         true <- stacks >= event.param2 do
      {:ok, invoker_guid}
    else
      _ -> :skip
    end
  end

  defp satisfy(state, %AIEvent{event_type: :target_missing_aura} = event, invoker_guid, %Context{perception: perception}) do
    with true <- in_combat?(state),
         target when is_integer(target) <- victim(state),
         stacks when is_integer(stacks) <- perceived_aura_stacks(perception, target, event.param1),
         true <- stacks < event.param2 do
      {:ok, invoker_guid}
    else
      _ -> :skip
    end
  end

  defp satisfy(state, %AIEvent{event_type: :victim_rooted}, invoker_guid, %Context{perception: perception}) do
    with true <- in_combat?(state),
         target when is_integer(target) <- victim(state),
         %{root_aura?: true} <- Perception.metadata(perception, target) do
      {:ok, invoker_guid}
    else
      _ -> :skip
    end
  end

  defp satisfy(_state, %AIEvent{event_type: :kill} = event, invoker_guid, %Context{}) do
    if event.param3 == 1 and Guid.entity_type(invoker_guid) != :player do
      :skip
    else
      {:ok, invoker_guid}
    end
  end

  defp satisfy(_state, %AIEvent{event_type: event_type}, invoker_guid, %Context{})
       when event_type in @unconditional_events do
    {:ok, invoker_guid}
  end

  defp satisfy(_state, %AIEvent{}, _invoker_guid, %Context{}), do: :skip

  defp find_injured_friendly(state, %AIEvent{param2: radius}, %Context{} = context) do
    entry = %CreatureSpell{
      cast_target: :friendly_injured,
      target_param1: normalize_radius(radius),
      target_param2: 1
    }

    MobSpells.resolve_target(state, entry, nil, context)
  end

  defp normalize_radius(radius) when is_number(radius) and radius > 0, do: radius
  defp normalize_radius(_radius), do: @friendly_hp_default_radius

  defp find_ooc_los_unit(state, %AIEvent{param1: reaction, param2: radius} = event, %Context{} = context) do
    perception = context.perception
    source = Perception.actor(perception, state.object.guid)

    perception
    |> nearby_units(normalize_radius(radius))
    |> Enum.filter(fn {guid, _distance} ->
      Perception.line_of_sight?(perception, guid) and
        reaction_allows?(reaction, source, Perception.actor(perception, guid)) and
        condition_met?(state, event.condition, guid, context)
    end)
    |> Enum.min_by(&elem(&1, 1), fn -> nil end)
    |> case do
      {guid, _distance} -> guid
      nil -> nil
    end
  end

  defp nearby_units(perception, radius) do
    Perception.nearby(perception, :mobs, radius) ++ Perception.nearby(perception, :players, radius)
  end

  defp find_friendly(state, radius, %Context{perception: perception}, predicate) when is_function(predicate, 1) do
    source = Perception.actor(perception, state.object.guid)

    state
    |> friendly_candidates(perception, normalize_radius(radius))
    |> Enum.find_value(fn {guid, target} ->
      if friendly_candidate?(source, target) and predicate.(target), do: guid
    end)
  end

  defp friendly_candidates(state, perception, radius) do
    self_metadata = %{
      guid: state.object.guid,
      alive?: not Entity.dead?(state),
      in_combat: in_combat?(state),
      unit_flags: state.unit.flags,
      aura_stacks: AuraCore.spell_stacks(state),
      crowd_controlled?: AuraCore.crowd_controlled?(state)
    }

    nearby =
      perception
      |> nearby_units(radius)
      |> Enum.flat_map(fn {guid, _distance} ->
        case Perception.metadata(perception, guid) do
          metadata when is_map(metadata) -> [{guid, Perception.actor(perception, guid)}]
          _missing -> []
        end
      end)

    [{state.object.guid, self_metadata} | nearby]
  end

  defp friendly_candidate?(source, %{alive?: true, in_combat: true} = target) do
    selectable?(Map.get(target, :unit_flags)) and not Hostility.hostile?(source, target)
  end

  defp friendly_candidate?(_source, _target), do: false

  defp selectable?(flags) when is_integer(flags), do: Bitwise.band(flags, 0x02000000) == 0
  defp selectable?(_flags), do: true

  defp reaction_allows?(0, _source, _target), do: true
  defp reaction_allows?(1, source, target), do: Hostility.hostile?(source, target)
  defp reaction_allows?(2, source, target), do: not Hostility.hostile?(source, target)
  defp reaction_allows?(_reaction, _source, _target), do: false

  defp aura_stacks(state, spell_id), do: state |> AuraCore.spell_stacks() |> Map.get(spell_id, 0)

  defp perceived_aura_stacks(perception, guid, spell_id) do
    case Perception.metadata(perception, guid) do
      %{aura_stacks: stacks} when is_map(stacks) -> Map.get(stacks, spell_id, 0)
      _metadata -> 0
    end
  end

  defp pct_within?(pct, %AIEvent{param1: max_pct, param2: min_pct}) when is_number(pct) do
    pct <= max_pct and pct >= min_pct
  end

  defp pct_within?(_pct, _event), do: false

  defp mana_pct(state), do: Entity.mana_pct(state)

  defp update_repeat_timer(%Blackboard{} = blackboard, %AIEvent{} = event, index, now, %Context{random: random}) do
    case repeat_params(event) do
      nil ->
        blackboard

      {min_ms, max_ms} when max_ms >= min_ms ->
        put_timer(blackboard, index, now + Random.between(random, min_ms, max_ms))

      _invalid ->
        disable(blackboard, index)
    end
  end

  defp repeat_params(%AIEvent{event_type: event_type} = event)
       when event_type in [:kill, :victim_rooted, :target_casting], do: {event.param1, event.param2}

  defp repeat_params(%AIEvent{event_type: event_type} = event)
       when event_type in [:summoned_unit, :summoned_just_died, :summoned_just_despawn],
       do: {event.param2, event.param3}

  defp repeat_params(%AIEvent{event_type: event_type} = event)
       when event_type in [
              :timer_in_combat,
              :timer_ooc,
              :hp,
              :mana,
              :target_hp,
              :target_mana,
              :range,
              :ooc_los,
              :friendly_hp,
              :friendly_is_cc,
              :friendly_missing_buff,
              :hit_by_spell,
              :spell_hit_target,
              :movement_inform,
              :aura,
              :target_aura,
              :missing_aura,
              :target_missing_aura
            ] do
    {event.param3, event.param4}
  end

  defp repeat_params(%AIEvent{}), do: nil

  defp maybe_disable(%Blackboard{} = blackboard, %AIEvent{repeatable?: true}, _index), do: blackboard
  defp maybe_disable(%Blackboard{} = blackboard, %AIEvent{}, index), do: disable(blackboard, index)

  defp chance_passes?(%AIEvent{chance: chance}, random) when is_integer(chance) and chance < 100 do
    Random.integer(random, 100) <= chance
  end

  defp chance_passes?(%AIEvent{}, _random), do: true

  defp casting_allows?(state, %AIEvent{not_casting?: true}), do: is_nil(state.internal.casting)
  defp casting_allows?(_state, %AIEvent{}), do: true

  defp control_allows?(state, %AIEvent{pause_while_stunned?: true}), do: not AuraCore.has_aura?(state, :mod_stun)
  defp control_allows?(_state, %AIEvent{}), do: true

  defp victim_allows?(state, %AIEvent{victim_in_melee?: true}, %Context{} = context) do
    target = victim(state)
    Navigation.target_valid_same_map?(state, target, context) and CombatBT.in_melee_range?(state, target, context)
  end

  defp victim_allows?(_state, %AIEvent{}, %Context{}), do: true

  defp ensure_init(%Blackboard{event_ai: %EventAIMemory{timers: timers}} = blackboard, _events, _now, %Context{})
       when is_map(timers) do
    blackboard
  end

  defp ensure_init(%Blackboard{} = blackboard, events, now, %Context{} = context) do
    event_ai = %{blackboard.event_ai | timers: %{}, disabled: MapSet.new(), pending: %{}, last_timer_update_at: now}
    reset_ooc(%{blackboard | event_ai: event_ai}, events, now, context)
  end

  defp reset_for_combat(%Blackboard{} = blackboard, events, now, %Context{random: random}) do
    event_ai = %{blackboard.event_ai | timers: %{}, disabled: MapSet.new(), pending: %{}, last_timer_update_at: now}
    blackboard = %{blackboard | event_ai: event_ai}

    events
    |> Enum.with_index()
    |> Enum.reduce(blackboard, fn
      {%AIEvent{event_type: :timer_in_combat} = event, index}, blackboard ->
        put_timer(blackboard, index, now + Random.between(random, event.param1, event.param2))

      {%AIEvent{}, _index}, blackboard ->
        blackboard
    end)
  end

  defp reset_ooc(%Blackboard{event_ai: %EventAIMemory{timers: timers}} = blackboard, events, now, %Context{
         random: random
       })
       when is_map(timers) do
    blackboard = %{blackboard | event_ai: %{blackboard.event_ai | last_timer_update_at: now}}

    events
    |> Enum.with_index()
    |> Enum.reduce(blackboard, fn
      {%AIEvent{event_type: :timer_ooc} = event, index}, blackboard ->
        blackboard
        |> put_timer(index, now + Random.between(random, event.param1, event.param2))
        |> enable(index)

      {%AIEvent{}, _index}, blackboard ->
        blackboard
    end)
  end

  defp reset_ooc(%Blackboard{} = blackboard, _events, _now, %Context{}), do: blackboard

  defp enabled?(%Blackboard{event_ai: %EventAIMemory{disabled: %MapSet{} = disabled}} = blackboard, index) do
    not MapSet.member?(disabled, index) and not awaiting_result?(blackboard.event_ai.pending, index)
  end

  defp enabled?(%Blackboard{}, _index), do: true

  defp awaiting_result?(pending, index) do
    Enum.any?(pending, fn {{pending_index, _token}, %EventAIMemory.Actions{checked?: checked?}} ->
      pending_index == index and checked?
    end)
  end

  defp disable(%Blackboard{event_ai: %EventAIMemory{disabled: %MapSet{} = disabled}} = blackboard, index) do
    %{blackboard | event_ai: %{blackboard.event_ai | disabled: MapSet.put(disabled, index)}}
  end

  defp disable(%Blackboard{} = blackboard, index) do
    %{blackboard | event_ai: %{blackboard.event_ai | disabled: MapSet.new([index])}}
  end

  defp enable(%Blackboard{event_ai: %EventAIMemory{disabled: %MapSet{} = disabled}} = blackboard, index) do
    %{blackboard | event_ai: %{blackboard.event_ai | disabled: MapSet.delete(disabled, index)}}
  end

  defp enable(%Blackboard{} = blackboard, _index), do: blackboard

  defp put_timer(%Blackboard{event_ai: %EventAIMemory{timers: timers}} = blackboard, index, ready_at) do
    %{blackboard | event_ai: %{blackboard.event_ai | timers: Map.put(timers || %{}, index, ready_at)}}
  end

  defp due?(%Blackboard{} = blackboard, index, now) when is_integer(now) do
    case timer_at(blackboard, index) do
      nil -> true
      ready_at -> now >= ready_at
    end
  end

  defp timer_at(%Blackboard{event_ai: %EventAIMemory{timers: timers}}, index) when is_map(timers) do
    Map.get(timers, index)
  end

  defp timer_at(%Blackboard{}, _index), do: nil

  defp victim(%{unit: %Unit{target: target}}) when is_integer(target) and target > 0, do: target
  defp victim(_state), do: nil

  defp in_combat?(%{internal: %Internal{in_combat: true}}), do: true
  defp in_combat?(_state), do: false
end
