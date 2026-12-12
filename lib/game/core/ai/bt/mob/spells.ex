defmodule ThistleTea.Game.Core.AI.BT.Mob.Spells do
  @moduledoc """
  Spell-list casting subtree for mobs, following vmangos `creature_spells`
  semantics: per-spell timers rolled from initial delays on combat entry, one
  cast attempt per list tick, target resolution by cast-target type, and the
  main-ranged stance that holds a caster at range while its primary spell
  keeps succeeding.
  """
  import Bitwise, only: [&&&: 2]

  alias ThistleTea.Game.Core.AI.BT
  alias ThistleTea.Game.Core.AI.BT.Blackboard
  alias ThistleTea.Game.Core.AI.BT.Context
  alias ThistleTea.Game.Core.AI.BT.Context.Perception
  alias ThistleTea.Game.Core.AI.BT.Context.Random
  alias ThistleTea.Game.Core.AI.BT.Distancing
  alias ThistleTea.Game.Core.AI.BT.Pet.Autocast
  alias ThistleTea.Game.Core.AI.CreatureSpell
  alias ThistleTea.Game.Core.AI.CreatureSpellList
  alias ThistleTea.Game.Core.AI.HostileTarget
  alias ThistleTea.Game.Core.AI.Script
  alias ThistleTea.Game.Core.Aura, as: AuraCore
  alias ThistleTea.Game.Core.Combat, as: CombatCore
  alias ThistleTea.Game.Core.Combat.Hostility
  alias ThistleTea.Game.Core.Creature.CharmSpells
  alias ThistleTea.Game.Core.Effects
  alias ThistleTea.Game.Core.Entity
  alias ThistleTea.Game.Core.Entity.Component.Internal
  alias ThistleTea.Game.Core.Entity.Component.Internal.Creature
  alias ThistleTea.Game.Core.Entity.Component.Internal.Pet
  alias ThistleTea.Game.Core.Entity.Component.MovementBlock
  alias ThistleTea.Game.Core.Entity.Component.Unit
  alias ThistleTea.Game.Core.Entity.Mob
  alias ThistleTea.Game.Core.Movement
  alias ThistleTea.Game.Core.Spell
  alias ThistleTea.Game.Core.Spell.Casting
  alias ThistleTea.Game.Core.Spell.CastValidation
  alias ThistleTea.Game.Core.Spell.Range
  alias ThistleTea.Game.Core.Spell.Target

  require HostileTarget

  @list_tick_ms 1_200
  @channel_wake_ms 50
  @unit_flag_in_combat 0x00080000
  @unit_flag_not_selectable 0x02000000
  @injured_default_radius 30.0
  @injured_default_threshold 50

  def list_tick_ms, do: @list_tick_ms

  def observation_radius(%Mob{internal: %Internal{pet: %Pet{}, spellbook: spellbook}} = state) when is_map(spellbook) do
    Enum.reduce(CharmSpells.control_spells(state), 0.0, fn {_id, spell}, radius ->
      max(radius, Range.maximum(state, spell) || 0.0)
    end)
  end

  def observation_radius(%Mob{internal: %Internal{spellbook: spellbook}} = state) when is_map(spellbook) do
    spells = entries(state, Blackboard.ensure(state.internal.blackboard))

    Enum.reduce(spells, 0.0, fn
      %CreatureSpell{cast_target: target} = entry, radius
      when target in [:friendly_injured, :friendly_injured_except] ->
        spell = Map.get(spellbook, entry.spell_id)
        max(radius, injured_search_radius(state, entry, spell))

      _entry, radius ->
        radius
    end)
  end

  def observation_radius(%Mob{}), do: 0.0

  def step do
    BT.sequence([
      BT.condition(&has_spells?/2),
      BT.action(&try_cast/3)
    ])
  end

  def hold_ranged_step do
    BT.sequence([
      BT.condition(&holding_ranged?/2),
      BT.action(&hold_ranged_wait/3)
    ])
  end

  def has_spells?(%Mob{} = state, %Blackboard{} = blackboard), do: entries(state, blackboard) != []
  def has_spells?(_state, _blackboard), do: false

  def holding_ranged?(%Mob{} = state, %Blackboard{} = blackboard) do
    has_spells?(state, blackboard) and not Blackboard.combat_movement?(blackboard, state) and
      not Blackboard.melee_enabled?(blackboard, state)
  end

  def holding_ranged?(_state, _blackboard), do: false

  def next_spell_delay(%Mob{} = state, %Blackboard{} = blackboard, now) do
    if has_spells?(state, blackboard) do
      Blackboard.delay_until(blackboard, :next_spell_list_at, now)
    end
  end

  def try_cast(%Mob{} = state, %Blackboard{} = blackboard, %Context{now: now, random: random} = context, options \\ []) do
    spells = entries(state, blackboard)
    blackboard = ensure_spell_timers(blackboard, spells, now, random)

    if Blackboard.ready_for?(blackboard, :next_spell_list_at, now) do
      blackboard = Blackboard.put_next_at(blackboard, :next_spell_list_at, @list_tick_ms, now)
      attempt_ready_spells(state, blackboard, spells, context, options)
    else
      {:failure, state, blackboard}
    end
  end

  def hold_ranged_wait(%Mob{} = state, %Blackboard{} = blackboard, %Context{now: now}) do
    state = halt_movement(state, now)
    delay_ms = max(Blackboard.delay_until(blackboard, :next_spell_list_at, now), 1)
    {BT.running(min(delay_ms, @list_tick_ms), :spell_list), state, blackboard}
  end

  def entries(%Mob{}, %Blackboard{spells: %{list: %CreatureSpellList{spells: spells}}}), do: spells

  def entries(%Mob{internal: %Internal{creature: %Creature{spells: spells}}} = state, %Blackboard{})
      when is_list(spells) do
    if CharmSpells.controlled?(state), do: CharmSpells.entries(state), else: spells
  end

  def entries(%Mob{}, %Blackboard{}), do: []

  def set_list(%Blackboard{} = blackboard, %CreatureSpellList{} = list, %Context{now: now, random: random}) do
    timers =
      list.spells
      |> Enum.with_index()
      |> Map.new(fn {entry, index} -> {index, now + roll_initial_delay(entry, random)} end)

    %{blackboard | spells: %{blackboard.spells | list: list, timers: timers, next_list_at: 0}}
  end

  defp ensure_spell_timers(%Blackboard{} = blackboard, spells, now, random) do
    case blackboard.spells.timers do
      timers when is_map(timers) ->
        blackboard

      _ ->
        Enum.reduce(Enum.with_index(spells), blackboard, fn {entry, index}, acc ->
          Blackboard.put_spell_timer(acc, index, roll_initial_delay(entry, random), now)
        end)
    end
  end

  defp attempt_ready_spells(%Mob{} = state, %Blackboard{} = blackboard, spells, %Context{} = context, options) do
    spells
    |> Enum.with_index()
    |> Enum.filter(fn {entry, _index} -> not Keyword.get(options, :self_only?, false) or entry.cast_target == :self end)
    |> Enum.reduce_while({:failure, state, blackboard}, fn {entry, index}, {_status, state, blackboard} ->
      attempt_if_ready(state, blackboard, entry, index, context)
    end)
  end

  defp attempt_if_ready(%Mob{} = state, %Blackboard{} = blackboard, entry, index, %Context{now: now} = context) do
    if Blackboard.spell_timer_ready?(blackboard, index, now) do
      case attempt_cast(state, blackboard, entry, index, context) do
        {:cast, status, state, blackboard} -> {:halt, {status, state, blackboard}}
        {:skip, state, blackboard} -> {:cont, {:failure, state, blackboard}}
      end
    else
      {:cont, {:failure, state, blackboard}}
    end
  end

  def attempt_scripted_cast(
        %Mob{} = state,
        %Blackboard{} = blackboard,
        %CreatureSpell{} = entry,
        target_guid,
        %Context{} = context
      ) do
    case attempt_commanded_cast(state, blackboard, entry, target_guid, context) do
      {:ok, result} -> result
      {:error, _reason} -> {state, blackboard}
    end
  end

  def attempt_commanded_cast(
        %Mob{} = state,
        %Blackboard{} = blackboard,
        %CreatureSpell{} = entry,
        target_guid,
        %Context{} = context
      )
      when is_integer(target_guid) and target_guid > 0 do
    attempt_commanded_cast(state, blackboard, entry, Target.unit(target_guid), context)
  end

  def attempt_commanded_cast(state, blackboard, entry, targets, context) do
    attempt_commanded_cast(state, blackboard, entry, targets, context, [])
  end

  def attempt_commanded_cast(
        %Mob{} = state,
        %Blackboard{} = blackboard,
        %CreatureSpell{} = entry,
        %Target{} = targets,
        %Context{now: now} = context,
        options
      ) do
    spell = lookup_spell(state, entry.spell_id)
    target_guid = Target.unit_guid(targets)

    with true <- not is_nil(spell),
         true <- flags_allow?(state, entry, target_guid, context),
         {:ok, state} <- release_previous_cast(state, entry, now),
         :ok <-
           CastValidation.validate(
             state,
             spell,
             targets,
             build_target_info(state, target_guid, context),
             now,
             Keyword.put(options, :spell_area, context.spell_area)
           ) do
      state = %{state | internal: %{state.internal | blackboard: blackboard}}
      state = scripted_cast(state, spell, targets, target_guid, context)
      {:ok, {state, state.internal.blackboard}}
    else
      {:error, reason} -> {:error, reason}
      :busy -> {:error, :spell_in_progress}
      _ -> {:error, :bad_targets}
    end
  end

  def attempt_commanded_cast(_state, _blackboard, _entry, _targets, _context, _options), do: {:error, :bad_targets}

  defp release_previous_cast(%Mob{internal: %Internal{casting: nil}} = state, _entry, _now), do: {:ok, state}

  defp release_previous_cast(%Mob{} = state, %CreatureSpell{} = entry, now) do
    if CreatureSpell.flag?(entry, :interrupt_previous) do
      {:ok, Casting.cancel(state, now)}
    else
      :busy
    end
  end

  defp scripted_cast(%Mob{} = state, %Spell{} = spell, targets, target_guid, %Context{now: now} = context) do
    state =
      state
      |> prepare_to_cast(spell, target_guid, context)
      |> Effects.enqueue(Effects.spell_start(state.object.guid, spell.id, spell.cast_time_ms || 0, targets))
      |> Casting.start(spell, targets, now)

    finish_if_instant(state, spell, now)
  end

  defp finish_if_instant(%Mob{internal: %Internal{casting: nil}} = state, _spell, _now), do: state

  defp finish_if_instant(%Mob{} = state, %Spell{} = spell, now) do
    if (spell.cast_time_ms || 0) == 0 and not Spell.attribute?(spell, :channeled) do
      Casting.complete(state, now)
    else
      state
    end
  end

  defp attempt_cast(%Mob{} = state, %Blackboard{} = blackboard, %CreatureSpell{} = entry, index, %Context{} = context) do
    spell = lookup_spell(state, entry.spell_id)
    target_guid = resolve_target(state, entry, spell, context)

    cond do
      is_nil(spell) or is_nil(target_guid) ->
        {:skip, state, blackboard}

      not flags_allow?(state, entry, target_guid, context) ->
        {:skip, state, blackboard}

      not Autocast.allowed?(state, spell, target_guid, context) ->
        {:skip, state, blackboard}

      true ->
        validate_and_cast(state, blackboard, entry, index, spell, target_guid, context)
    end
  end

  defp validate_and_cast(
         %Mob{} = state,
         %Blackboard{} = blackboard,
         entry,
         index,
         spell,
         target_guid,
         %Context{now: now, random: random} = context
       ) do
    targets = Target.unit(target_guid)

    case CastValidation.validate(state, spell, targets, build_target_info(state, target_guid, context), now,
           spell_area: context.spell_area
         ) do
      :ok ->
        if probability_passes?(entry, random) do
          start_spell_cast(state, blackboard, entry, index, spell, targets, target_guid, context)
        else
          blackboard =
            blackboard
            |> Blackboard.put_spell_timer(index, roll_repeat_delay(entry, random), now)
            |> maybe_resume_movement(entry)

          {:skip, state, blackboard}
        end

      {:error, _reason} ->
        {:skip, state, maybe_resume_movement(blackboard, entry)}
    end
  end

  defp start_spell_cast(
         %Mob{} = state,
         %Blackboard{} = blackboard,
         entry,
         index,
         spell,
         targets,
         target_guid,
         %Context{now: now, random: random} = context
       ) do
    blackboard = Blackboard.put_spell_timer(blackboard, index, roll_repeat_delay(entry, random), now)
    {state, blackboard} = maybe_hold_ranged(state, blackboard, entry)
    state = %{state | internal: %{state.internal | blackboard: blackboard}}

    state =
      state
      |> prepare_to_cast(spell, target_guid, context)
      |> Effects.enqueue(Effects.spell_start(state.object.guid, spell.id, spell.cast_time_ms || 0, targets))
      |> Casting.start(spell, targets, now)
      |> run_cast_script(entry, target_guid, context)

    finish_or_schedule(state, spell, now)
  end

  defp run_cast_script(%Mob{internal: %Internal{casting: nil}} = state, _entry, _target_guid, _context), do: state
  defp run_cast_script(%Mob{} = state, %CreatureSpell{script: []}, _target_guid, _context), do: state

  defp run_cast_script(%Mob{} = state, %CreatureSpell{script: steps}, target_guid, %Context{} = context) do
    {state, blackboard} = Script.run(state, state.internal.blackboard, steps, target_guid, context)
    %{state | internal: %{state.internal | blackboard: blackboard}}
  end

  defp finish_or_schedule(%Mob{internal: %Internal{casting: nil}} = state, _spell, _now) do
    {:cast, :failure, state, state.internal.blackboard}
  end

  defp finish_or_schedule(%Mob{} = state, %Spell{} = spell, now) do
    if (spell.cast_time_ms || 0) == 0 and not Spell.attribute?(spell, :channeled) do
      state = Casting.complete(state, now)
      {:cast, :failure, state, state.internal.blackboard}
    else
      {:cast, BT.running(cast_wake_delay(spell), :casting), state, state.internal.blackboard}
    end
  end

  defp cast_wake_delay(%Spell{cast_time_ms: cast_time_ms}) when is_integer(cast_time_ms) and cast_time_ms > 0 do
    cast_time_ms
  end

  defp cast_wake_delay(_spell), do: @channel_wake_ms

  defp prepare_to_cast(%Mob{} = state, %Spell{} = spell, target_guid, %Context{now: now} = context) do
    if (spell.cast_time_ms || 0) > 0 or Spell.attribute?(spell, :channeled) do
      state
      |> halt_movement(now)
      |> face_target(target_guid, context)
    else
      state
    end
  end

  defp halt_movement(%Mob{} = state, now) do
    if Movement.moving?(state, now) do
      state
      |> Movement.stop(now)
    else
      state
    end
  end

  defp face_target(%Mob{object: %{guid: guid}} = state, target_guid, %Context{perception: perception})
       when target_guid != guid do
    case Perception.position(perception, target_guid) do
      {world, tx, ty, _tz} when world == state.internal.world ->
        set_orientation_towards(state, {tx, ty})

      _ ->
        state
    end
  end

  defp face_target(%Mob{} = state, _target_guid, %Context{}), do: state

  defp set_orientation_towards(
         %Mob{movement_block: %MovementBlock{position: {mx, my, mz, _o}} = movement_block} = state,
         {tx, ty}
       ) do
    orientation = :math.atan2(ty - my, tx - mx)
    %{state | movement_block: %{movement_block | position: {mx, my, mz, orientation}}}
  end

  defp set_orientation_towards(%Mob{} = state, _target), do: state

  defp lookup_spell(%Mob{internal: %Internal{spellbook: spellbook}}, spell_id) when is_map(spellbook) do
    Map.get(spellbook, spell_id)
  end

  defp lookup_spell(_state, _spell_id), do: nil

  def resolve_target(%Mob{internal: %Internal{pet: %Pet{}}} = state, _entry, %Spell{} = spell, %Context{} = context) do
    state
    |> Autocast.candidates(spell, context)
    |> Enum.find(fn guid ->
      Autocast.allowed?(state, spell, guid, context) and
        CastValidation.validate_target(state, spell, Target.unit(guid), build_target_info(state, guid, context)) == :ok
    end)
  end

  def resolve_target(%Mob{object: %{guid: guid}}, %CreatureSpell{cast_target: :self}, _spell, %Context{}) do
    guid
  end

  def resolve_target(%Mob{unit: %Unit{target: target}}, %CreatureSpell{cast_target: :victim}, _spell, %Context{})
      when is_integer(target) and target > 0, do: target

  def resolve_target(%Mob{} = state, %CreatureSpell{cast_target: kind} = entry, spell, %Context{} = context)
      when HostileTarget.selector?(kind) do
    HostileTarget.select(state, kind, entry.target_param1, spell, context)
  end

  def resolve_target(
        %Mob{} = state,
        %CreatureSpell{cast_target: :friendly_injured} = entry,
        spell,
        %Context{} = context
      ) do
    find_injured_friendly(state, entry, spell, nil, context)
  end

  def resolve_target(
        %Mob{object: %{guid: guid}} = state,
        %CreatureSpell{cast_target: :friendly_injured_except} = entry,
        spell,
        %Context{} = context
      ) do
    find_injured_friendly(state, entry, spell, guid, context)
  end

  def resolve_target(
        %Mob{object: %{guid: guid}} = state,
        %CreatureSpell{cast_target: :friendly_missing_buff} = entry,
        _spell,
        %Context{}
      ) do
    if !AuraCore.has_spell?(state, missing_buff_spell_id(entry)), do: guid
  end

  def resolve_target(_state, _entry, _spell, %Context{}), do: nil

  defp find_injured_friendly(
         %Mob{object: %{guid: guid}} = state,
         %CreatureSpell{} = entry,
         spell,
         except_guid,
         %Context{} = context
       ) do
    radius = injured_search_radius(state, entry, spell)
    threshold = injured_threshold(entry)

    candidates =
      self_injured_candidate(state, threshold, except_guid) ++
        nearby_injured_candidates(state, radius, threshold, except_guid || guid, context)

    case Enum.max_by(candidates, fn {_guid, missing_pct} -> missing_pct end, fn -> nil end) do
      {target_guid, _missing_pct} -> target_guid
      nil -> nil
    end
  end

  defp self_injured_candidate(%Mob{object: %{guid: guid}} = state, threshold, except_guid) do
    missing_pct = 100 - Entity.health_pct(state)

    if guid != except_guid and missing_pct > threshold and not Entity.dead?(state) do
      [{guid, missing_pct}]
    else
      []
    end
  end

  defp nearby_injured_candidates(%Mob{} = state, radius, threshold, self_guid, %Context{perception: perception}) do
    (Perception.nearby(perception, :mobs, radius) ++ Perception.nearby(perception, :players, radius))
    |> Enum.flat_map(fn {candidate_guid, _distance} ->
      case injured_friendly_missing_pct(state, candidate_guid, threshold, perception) do
        missing_pct when is_number(missing_pct) and candidate_guid != self_guid -> [{candidate_guid, missing_pct}]
        _ -> []
      end
    end)
  end

  defp injured_friendly_missing_pct(%Mob{} = state, candidate_guid, threshold, perception) do
    with %{alive?: true} <- Perception.metadata(perception, candidate_guid),
         metadata = Perception.actor(perception, candidate_guid),
         true <- injured_candidate_flags_allow?(metadata),
         true <- Hostility.friendly?(Perception.actor(perception, state.object.guid), metadata),
         missing_pct when is_number(missing_pct) and missing_pct > threshold <- missing_health_pct(metadata) do
      missing_pct
    else
      _ -> nil
    end
  end

  defp injured_candidate_flags_allow?(%{unit_flags: flags}) when is_integer(flags) do
    (flags &&& @unit_flag_in_combat) != 0 and (flags &&& @unit_flag_not_selectable) == 0
  end

  defp injured_candidate_flags_allow?(_metadata), do: false

  defp missing_health_pct(%{health_pct: health_pct}) when is_number(health_pct), do: 100 - health_pct
  defp missing_health_pct(_metadata), do: nil

  defp injured_search_radius(_state, %CreatureSpell{target_param1: param1}, _spell)
       when is_number(param1) and param1 > 0 do
    param1 * 1.0
  end

  defp injured_search_radius(state, _entry, %Spell{range_yards: range} = spell) when is_number(range) and range > 0 do
    Range.maximum(state, spell)
  end

  defp injured_search_radius(_state, _entry, _spell), do: @injured_default_radius

  defp injured_threshold(%CreatureSpell{target_param2: param2}) when is_integer(param2) and param2 in 1..100 do
    param2
  end

  defp injured_threshold(_entry), do: @injured_default_threshold

  defp missing_buff_spell_id(%CreatureSpell{target_param2: param2}) when is_integer(param2) and param2 > 0 do
    param2
  end

  defp missing_buff_spell_id(%CreatureSpell{spell_id: spell_id}), do: spell_id

  def flags_allow?(%{object: %{}, unit: %Unit{}} = state, %CreatureSpell{} = entry, target_guid, %Context{} = context) do
    movement_allows_cast?(state, entry) and target_flags_allow?(state, entry, target_guid, context)
  end

  def flags_allow?(_state, _entry, _target_guid, _context), do: false

  defp movement_allows_cast?(state, entry), do: not Distancing.active?(state) or CreatureSpell.flag?(entry, :force_cast)

  defp target_flags_allow?(%{object: %{}} = state, entry, target_guid, context) do
    cond do
      CreatureSpell.flag?(entry, :target_unreachable) ->
        false

      CreatureSpell.flag?(entry, :target_casting) and
          not Perception.casting?(context.perception, target_guid, include_auto_repeat?: true) ->
        false

      CreatureSpell.flag?(entry, :aura_not_present) and target_has_spell?(state, target_guid, entry.spell_id, context) ->
        false

      CreatureSpell.flag?(entry, :only_in_melee) ->
        in_melee_range?(state, target_guid, context)

      CreatureSpell.flag?(entry, :not_in_melee) ->
        not in_melee_range?(state, target_guid, context)

      true ->
        true
    end
  end

  defp target_has_spell?(%{object: %{guid: guid}} = state, guid, spell_id, _context),
    do: AuraCore.has_spell?(state, spell_id)

  defp target_has_spell?(_state, target_guid, spell_id, %Context{perception: perception}) do
    case Perception.metadata(perception, target_guid) do
      %{aura_stacks: stacks} when is_map(stacks) -> Map.get(stacks, spell_id, 0) > 0
      _missing -> false
    end
  end

  defp in_melee_range?(%{object: %{guid: guid}}, target_guid, %Context{}) when target_guid == guid, do: false

  defp in_melee_range?(state, target_guid, %Context{perception: perception}) do
    case Perception.distance(perception, target_guid) do
      distance when is_number(distance) ->
        distance <= CombatCore.melee_reach(own_combat_reach(state), target_combat_reach(target_guid, perception))

      _ ->
        false
    end
  end

  defp own_combat_reach(%{unit: %Unit{combat_reach: reach}}) when is_number(reach) and reach > 0, do: reach
  defp own_combat_reach(_state), do: Unit.default_combat_reach()

  defp target_combat_reach(target_guid, perception) when is_integer(target_guid) do
    case Perception.metadata(perception, target_guid) do
      %{combat_reach: combat_reach} when is_number(combat_reach) and combat_reach > 0 -> combat_reach
      _ -> Unit.default_combat_reach()
    end
  end

  defp build_target_info(%Mob{}, nil, %Context{}), do: nil
  defp build_target_info(%Mob{object: %{guid: guid}}, target_guid, %Context{}) when target_guid == guid, do: :self

  defp build_target_info(%Mob{} = state, target_guid, %Context{perception: perception}) do
    case Perception.metadata(perception, target_guid) do
      nil ->
        :unknown

      _metadata ->
        metadata = Perception.actor(perception, target_guid)
        source = Perception.actor(perception, state.object.guid)

        %{
          guid: target_guid,
          unit_flags: Map.get(metadata, :unit_flags, 0),
          charmed_by: Map.get(metadata, :charmed_by),
          feigning_death?: Map.get(metadata, :feigning_death?, false),
          shapeshift_form: Map.get(metadata, :shapeshift_form, 0),
          owner_guid: Map.get(metadata, :owner_guid),
          alive?: Map.get(metadata, :alive?, true),
          hostile?: Hostility.hostile?(source, metadata),
          friendly?: Hostility.friendly?(source, metadata),
          attackable?: Hostility.attackable?(source, metadata),
          creature_type: Map.get(metadata, :creature_type),
          dispel_options: Map.get(metadata, :dispel_options, MapSet.new()),
          friendly_mechanic_immunities: Map.get(metadata, :friendly_mechanic_immunities, MapSet.new()),
          invulnerability_interruptible?: Map.get(metadata, :invulnerability_interruptible?, false),
          aura_sources: Map.get(metadata, :aura_sources, MapSet.new()),
          health_pct: Map.get(metadata, :health_pct),
          power_type: Map.get(metadata, :power_type),
          level: Map.get(metadata, :level),
          combat_reach: Map.get(metadata, :combat_reach),
          lateral_speed: Map.get(metadata, :lateral_speed, 0.0),
          orientation: Map.get(metadata, :orientation),
          position: Perception.position(perception, target_guid),
          los?: Perception.line_of_sight?(perception, target_guid)
        }
    end
  end

  defp probability_passes?(%CreatureSpell{probability: probability}, random)
       when is_integer(probability) and probability < 100 do
    Random.integer(random, 100) <= probability
  end

  defp probability_passes?(_entry, _random), do: true

  defp roll_initial_delay(%CreatureSpell{delay_initial_min_ms: min_ms, delay_initial_max_ms: max_ms}, random) do
    Random.between(random, min_ms, max_ms)
  end

  defp roll_repeat_delay(%CreatureSpell{delay_repeat_min_ms: min_ms, delay_repeat_max_ms: max_ms}, random) do
    Random.between(random, min_ms, max_ms)
  end

  defp maybe_hold_ranged(%Mob{} = state, %Blackboard{} = blackboard, %CreatureSpell{} = entry) do
    if CreatureSpell.flag?(entry, :main_ranged) do
      blackboard =
        blackboard
        |> Blackboard.set_combat_movement(false)
        |> Blackboard.set_melee_enabled(false)
        |> Blackboard.clear_attack_started()

      {enqueue_attack_stop(state), blackboard}
    else
      {state, blackboard}
    end
  end

  defp enqueue_attack_stop(%Mob{object: %{guid: guid}, unit: %Unit{target: target}} = state)
       when is_integer(target) and target > 0 do
    Effects.enqueue(state, Effects.attack_stop(guid, target))
  end

  defp enqueue_attack_stop(%Mob{} = state), do: state

  defp maybe_resume_movement(%Blackboard{} = blackboard, %CreatureSpell{} = entry) do
    if CreatureSpell.flag?(entry, :main_ranged) do
      blackboard |> Blackboard.set_combat_movement(true) |> Blackboard.set_melee_enabled(true)
    else
      blackboard
    end
  end
end
