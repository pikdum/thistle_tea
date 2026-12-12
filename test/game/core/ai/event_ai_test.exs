defmodule ThistleTea.Game.Core.AI.EventAITest do
  use ExUnit.Case, async: true

  alias ThistleTea.Game.Core.AI.AIEvent
  alias ThistleTea.Game.Core.AI.BT.Blackboard
  alias ThistleTea.Game.Core.AI.BT.Context
  alias ThistleTea.Game.Core.AI.BT.Context.Perception
  alias ThistleTea.Game.Core.AI.BT.Context.Perception.Observation
  alias ThistleTea.Game.Core.AI.EventAI
  alias ThistleTea.Game.Core.AI.ScriptStep
  alias ThistleTea.Game.Core.Aura, as: AuraCore
  alias ThistleTea.Game.Core.Aura.Holder
  alias ThistleTea.Game.Core.Condition
  alias ThistleTea.Game.Core.Condition.Subject
  alias ThistleTea.Game.Core.Effects
  alias ThistleTea.Game.Core.Entity.Component.Internal
  alias ThistleTea.Game.Core.Entity.Component.Internal.Creature
  alias ThistleTea.Game.Core.Entity.Component.MovementBlock
  alias ThistleTea.Game.Core.Entity.Component.Object
  alias ThistleTea.Game.Core.Entity.Component.Unit
  alias ThistleTea.Game.Core.Entity.Mob
  alias ThistleTea.Game.Core.Guid
  alias ThistleTea.Game.Core.Pet.SummonEvent
  alias ThistleTea.Game.Core.Quest.QuestLog
  alias ThistleTea.Game.Core.Spell
  alias ThistleTea.Game.Core.WorldRef
  alias ThistleTea.Test.Unique

  @talk_step %ScriptStep{command: :talk, texts: [%{text: "!", chat_type: :say, language: 0, emote_id: 0}]}

  describe "on_movement_inform/5" do
    test "requires exact motion type and point, including zero" do
      mob = mob(events: [event(:movement_inform, param1: 9, param2: 0)])

      for {type, point} <- [{2, 0}, {9, 1}] do
        {unchanged, _} = EventAI.on_movement_inform(mob, Blackboard.new(), type, point, Context.new(0))
        assert unchanged.internal.events == []
      end

      {fired, blackboard} = EventAI.on_movement_inform(mob, Blackboard.new(), 9, 0, Context.new(0))
      assert [%Effects.MonsterTalk{}] = fired.internal.events
      {disabled, _} = EventAI.on_movement_inform(mob, blackboard, 9, 0, Context.new(1_000))
      assert disabled.internal.events == []
    end

    test "uses the third and fourth parameters for repeats and ignores dead creatures" do
      mob = mob(events: [event(:movement_inform, param1: 2, param2: 37, param3: 100, param4: 100, repeatable?: true)])
      dead = %{mob | unit: %{mob.unit | health: 0}}
      {unchanged, _} = EventAI.on_movement_inform(dead, Blackboard.new(), 2, 37, Context.new(0))
      assert unchanged.internal.events == []
      {fired, blackboard} = EventAI.on_movement_inform(mob, Blackboard.new(), 2, 37, Context.new(0))
      assert [%Effects.MonsterTalk{}] = fired.internal.events
      {early, _} = EventAI.on_movement_inform(mob, blackboard, 2, 37, Context.new(99))
      assert early.internal.events == []
      {fired, _} = EventAI.on_movement_inform(mob, blackboard, 2, 37, Context.new(100))
      assert [%Effects.MonsterTalk{}] = fired.internal.events
    end
  end

  describe "on_summon_event/4" do
    test "matches exact creature entries and preserves the summon as action invoker" do
      for type <- [:summoned_unit, :summoned_just_died, :summoned_just_despawn] do
        mob = mob(events: [event(type, param1: 7), event(type, param1: 0)])
        summon = summon_event(type, 8)
        {unchanged, blackboard} = EventAI.on_summon_event(mob, Blackboard.new(), summon, Context.new(0))
        assert unchanged.internal.events == []
        summon = summon_event(type, 7)
        {fired, blackboard} = EventAI.on_summon_event(mob, blackboard, summon, Context.new(0))
        assert [%Effects.MonsterTalk{target_guid: guid}] = fired.internal.events
        assert guid == summon.observation.guid
        {unchanged, _} = EventAI.on_summon_event(mob, blackboard, summon, Context.new(1000))
        assert unchanged.internal.events == []
      end
    end

    test "uses the second and third parameters for independent edge cooldowns" do
      types = [:summoned_unit, :summoned_just_died, :summoned_just_despawn]
      events = Enum.map(types, &event(&1, param1: 7, param2: 100, param3: 100, repeatable?: true))
      mob = mob(events: events)

      blackboard =
        Enum.reduce(types, Blackboard.new(), fn type, blackboard ->
          {fired, blackboard} = EventAI.on_summon_event(mob, blackboard, summon_event(type, 7), Context.new(0))
          assert [%Effects.MonsterTalk{}] = fired.internal.events
          blackboard
        end)

      for type <- types do
        {early, _} = EventAI.on_summon_event(mob, blackboard, summon_event(type, 7), Context.new(99))
        assert early.internal.events == []
        {ready, _} = EventAI.on_summon_event(mob, blackboard, summon_event(type, 7), Context.new(100))
        assert [%Effects.MonsterTalk{}] = ready.internal.events
      end
    end

    test "does not consume a failing condition" do
      condition = %Condition{type: :alive, reverse?: true}
      event = event(:summoned_just_died, param1: 7, condition: condition, inverse_phase_mask: 2)
      mob = mob(events: [event])
      summon = summon_event(:summoned_just_died, 7)
      context = target_context(mob, summon.observation.guid, %{alive?: true})
      {blocked, blackboard} = EventAI.on_summon_event(mob, Blackboard.new(), summon, context)
      assert blocked.internal.events == []
      context = target_context(mob, summon.observation.guid, %{alive?: false})
      {fired, _} = EventAI.on_summon_event(mob, blackboard, summon, context)
      assert [%Effects.MonsterTalk{}] = fired.internal.events
    end
  end

  describe "on_group_member_died/6" do
    test "matches entry and original-leader status" do
      trigger = event(:group_member_died, param1: 7, param2: 1)
      state = mob(events: [trigger])
      context = Context.new(0)
      {wrong_entry, _} = EventAI.on_group_member_died(state, Blackboard.new(), 99, 8, true, context)
      {follower, _} = EventAI.on_group_member_died(state, Blackboard.new(), 99, 7, false, context)
      {leader, _} = EventAI.on_group_member_died(state, Blackboard.new(), 99, 7, true, context)
      assert wrong_entry.internal.events == []
      assert follower.internal.events == []
      assert [%Effects.MonsterTalk{}] = leader.internal.events
    end
  end

  describe "on_spawned/3" do
    test "fires spawned events" do
      mob = mob(events: [event(:spawned)])

      {mob, _blackboard} = EventAI.on_spawned(mob, Blackboard.new(), 0)

      assert [%Effects.MonsterTalk{}] = mob.internal.events
    end

    test "respects the inverse phase mask" do
      mob = mob(events: [event(:spawned, inverse_phase_mask: 0b1)])

      {mob, _blackboard} = EventAI.on_spawned(mob, Blackboard.new(), 0)

      assert mob.internal.events == []
    end

    test "enqueues exact-copy creature lifecycle facts without EventAI rows" do
      world = WorldRef.instance(329, 7)
      mob = mob(events: [], db_guid: 53_955, world: world)

      {mob, blackboard} = EventAI.on_spawned(mob, Blackboard.new(), 0)
      {mob, blackboard} = EventAI.enter_combat(mob, blackboard, Guid.from_low_guid(:player, 2), 1)
      {mob, blackboard} = EventAI.on_evade(mob, blackboard, 2)
      {mob, _blackboard} = EventAI.on_death(mob, blackboard, Guid.from_low_guid(:player, 2), 3)

      assert Enum.map(mob.internal.events, & &1.event) == [:spawned, :aggro, :evade, :death]

      assert Enum.all?(mob.internal.events, fn
               %Effects.InstanceCreatureEvent{
                 world: ^world,
                 creature_entry: 589,
                 db_guid: 53_955
               } ->
                 true

               _effect ->
                 false
             end)
    end
  end

  describe "on_death/5" do
    test "only flagged bosses request a raid save for a player or pet owner" do
      world = WorldRef.instance(249, 1)
      normal = mob(events: [], world: world)
      boss = %{normal | internal: %{normal.internal | creature: %{normal.internal.creature | static_flags2: 4}}}
      player = Guid.from_low_guid(:player, 2)
      pet = Guid.from_low_guid(:pet, 7, 3)
      context = target_context(boss, pet, %{owner_guid: player})

      {killed, _} = EventAI.on_death(boss, Blackboard.new(), pet, 0, context)
      assert [%Effects.InstanceCreatureEvent{event: :death, bind_player: ^player}] = killed.internal.events
      {killed, _} = EventAI.on_death(boss, Blackboard.new(), player, 0, Context.new(0))
      assert [%Effects.InstanceCreatureEvent{bind_player: ^player}] = killed.internal.events
      {killed, _} = EventAI.on_death(normal, Blackboard.new(), player, 0, context)
      assert [%Effects.InstanceCreatureEvent{bind_player: nil}] = killed.internal.events
      {killed, _} = EventAI.on_death(boss, Blackboard.new(), pet, 0, Context.new(0))
      assert [%Effects.InstanceCreatureEvent{bind_player: nil}] = killed.internal.events
    end
  end

  describe "on_reached_home/3" do
    test "fires reached_home events" do
      mob = mob(events: [event(:reached_home)])

      {mob, _blackboard} = EventAI.on_reached_home(mob, Blackboard.new(), 0)

      assert [%Effects.MonsterTalk{}] = mob.internal.events
    end
  end

  describe "conditions" do
    test "an event with a failing db_guid condition does not fire" do
      condition = %Condition{type: :db_guid, value1: 12_345}
      mob = mob(events: [event(:spawned, condition: condition)], db_guid: 99)

      {mob, _blackboard} = EventAI.on_spawned(mob, Blackboard.new(), 0)

      assert mob.internal.events == []
    end

    test "an event with a matching db_guid condition fires" do
      condition = %Condition{type: :db_guid, value1: 99}
      mob = mob(events: [event(:spawned, condition: condition)], db_guid: 99)

      {mob, _blackboard} = EventAI.on_spawned(mob, Blackboard.new(), 0)

      assert [%Effects.MonsterTalk{}] = mob.internal.events
    end

    test "source and invoker swap before evaluating an event condition" do
      invoker_guid = Guid.from_low_guid(:mob, 123, 456)
      condition = %Condition{type: :source_entry, value1: 123, swap_targets?: true}
      mob = mob(events: [event(:kill, condition: condition)], db_guid: 99)

      {mob, _blackboard} = EventAI.on_kill(mob, Blackboard.new(), invoker_guid, 0)

      assert [%Effects.MonsterTalk{}] = mob.internal.events
    end

    test "timed event conditions fall back to the current victim" do
      victim_guid = Guid.from_low_guid(:player, 456)
      condition = %Condition{type: :level, value1: 20, value2: 0}
      mob = mob(events: [event(:timer_in_combat, condition: condition)], in_combat: true, target: victim_guid)
      context = target_context(mob, victim_guid, %{level: 20})

      {mob, _blackboard} = EventAI.tick(mob, Blackboard.new(), 1_000, context)

      assert [%Effects.MonsterTalk{}] = mob.internal.events
    end

    test "timed environmental conditions use the current victim's scoped facts" do
      victim_guid = Guid.from_low_guid(:player, 457)
      condition = %Condition{entry: 2_319, type: :line_of_sight, reverse?: true}
      mob = mob(events: [event(:timer_in_combat, condition: condition)], in_combat: true, target: victim_guid)

      context =
        mob
        |> target_context(victim_guid, %{})
        |> then(fn context ->
          %{
            context
            | script_conditions: %{2_319 => :unmet},
              script_conditions_by_target: %{victim_guid => %{2_319 => :met}}
          }
        end)

      {mob, _blackboard} = EventAI.tick(mob, Blackboard.new(), 1_000, context)

      assert [%Effects.MonsterTalk{}] = mob.internal.events
    end

    test "an unknown event condition is denied" do
      condition = %Condition{entry: 9, type: :item_with_bank, value1: 100, value2: 1}
      mob = mob(events: [event(:spawned, condition: condition)], db_guid: 99)

      {mob, _blackboard} = EventAI.on_spawned(mob, Blackboard.new(), 0)

      assert mob.internal.events == []
    end

    test "a failing condition leaves the repeat timer unconsumed" do
      condition = %Condition{type: :db_guid, value1: 12_345}

      ooc_event =
        event(:timer_ooc,
          param1: 1_000,
          param2: 1_000,
          param3: 60_000,
          param4: 60_000,
          repeatable?: true,
          condition: condition
        )

      mob = mob(events: [ooc_event], db_guid: 99)

      {mob, blackboard} = EventAI.tick(mob, Blackboard.new(), 0)
      blackboard = Blackboard.reset_deadline(blackboard, :next_eventai_at)
      {mob, blackboard} = EventAI.tick(mob, blackboard, 1_100)
      assert mob.internal.events == []
      assert blackboard.event_ai.timers == %{0 => 1_000}
    end
  end

  describe "tick/3" do
    test "fires hp events within bounds and disables non-repeatable ones" do
      mob = mob(events: [event(:hp, param1: 15, param2: 0)], in_combat: true, health: 10)

      {mob, blackboard} = EventAI.tick(mob, Blackboard.new(), 1_000)
      assert [%Effects.MonsterTalk{}] = mob.internal.events

      mob = clear_events(mob)
      blackboard = Blackboard.reset_deadline(blackboard, :next_eventai_at)
      {mob, _blackboard} = EventAI.tick(mob, blackboard, 3_000)
      assert mob.internal.events == []
    end

    test "skips hp events above the threshold" do
      mob = mob(events: [event(:hp, param1: 15, param2: 0)], in_combat: true, health: 90)

      {mob, _blackboard} = EventAI.tick(mob, Blackboard.new(), 1_000)

      assert mob.internal.events == []
    end

    test "runs out-of-combat timers from their initial delay and repeats" do
      ooc_event = event(:timer_ooc, param1: 1_000, param2: 1_000, param3: 5_000, param4: 5_000, repeatable?: true)
      mob = mob(events: [ooc_event])

      {mob, blackboard} = EventAI.tick(mob, Blackboard.new(), 0)
      assert mob.internal.events == []

      blackboard = Blackboard.reset_deadline(blackboard, :next_eventai_at)
      {mob, blackboard} = EventAI.tick(mob, blackboard, 1_100)
      assert [%Effects.MonsterTalk{}] = mob.internal.events

      mob = clear_events(mob)
      blackboard = Blackboard.reset_deadline(blackboard, :next_eventai_at)
      {mob, blackboard} = EventAI.tick(mob, blackboard, 2_000)
      assert mob.internal.events == []

      blackboard = Blackboard.reset_deadline(blackboard, :next_eventai_at)
      {mob, _blackboard} = EventAI.tick(mob, blackboard, 6_200)
      assert [%Effects.MonsterTalk{}] = mob.internal.events
    end

    test "does not run out-of-combat timers while in combat" do
      mob =
        mob(
          events: [event(:timer_ooc, param1: 0, param2: 0, param3: 0, param4: 0, repeatable?: true)],
          in_combat: true
        )

      {mob, _blackboard} = EventAI.tick(mob, Blackboard.new(), 1_000)

      assert mob.internal.events == []
    end

    test "fires aura and missing-aura events from local stacks" do
      present = event(:aura, param1: 12_544, param2: 2)
      missing = event(:missing_aura, param1: 13_337, param2: 1)
      mob = mob(events: [present, missing], in_combat: true)
      holder = %Holder{spell: %Spell{id: 12_544}, stacks: 2}
      mob = %{mob | unit: %{mob.unit | auras: [holder]}}

      {mob, _blackboard} = EventAI.tick(mob, Blackboard.new(), 1_000)

      assert [%Effects.MonsterTalk{}, %Effects.MonsterTalk{}] = mob.internal.events
    end

    test "fires target aura checks from immutable perception" do
      target = Guid.from_low_guid(:player, 3)
      present = event(:target_aura, param1: 11_971, param2: 5)
      missing = event(:target_missing_aura, param1: 15_572, param2: 1)
      mob = mob(events: [present, missing], in_combat: true)
      mob = %{mob | unit: %{mob.unit | target: target}}
      context = target_context(mob, target, %{aura_stacks: %{11_971 => 5}})

      {mob, _blackboard} = EventAI.tick(mob, Blackboard.new(), 1_000, context)

      assert [%Effects.MonsterTalk{}, %Effects.MonsterTalk{}] = mob.internal.events
    end

    test "target casting polls the combat victim and only starts its repeat timer on a cast" do
      target = Unique.integer()
      trigger = event(:target_casting, param1: 5_000, param2: 5_000, repeatable?: true)
      mob = mob(events: [trigger], target: target, in_combat: true)

      for activity <- [nil, :auto_repeat, {:casting, 1_000}] do
        context = target_context(mob, target, %{spell_activity: activity})
        {unfired, memory} = EventAI.tick(mob, Blackboard.new(), 1_000, context)
        assert unfired.internal.events == []
        refute Map.has_key?(memory.event_ai.timers, 0)
      end

      context = target_context(mob, target, %{spell_activity: {:casting, 1_001}})
      idle = %{mob | internal: %{mob.internal | in_combat: false}}
      {unfired, _} = EventAI.tick(idle, Blackboard.new(), 1_000, context)
      assert unfired.internal.events == []

      {fired, memory} = EventAI.tick(mob, Blackboard.new(), 1_000, context)
      assert [%Effects.MonsterTalk{}] = fired.internal.events
      assert memory.event_ai.timers[0] == 6_000
    end

    test "fires victim-rooted events from immutable perception" do
      target = Guid.from_low_guid(:player, 3)
      rooted = event(:victim_rooted, param1: 10_000, param2: 10_000, repeatable?: true)
      mob = mob(events: [rooted], in_combat: true)
      mob = %{mob | unit: %{mob.unit | target: target}}
      context = target_context(mob, target, %{rooted?: true, root_aura?: true})

      {mob, blackboard} = EventAI.tick(mob, Blackboard.new(), 1_000, context)

      assert [%Effects.MonsterTalk{}] = mob.internal.events
      assert blackboard.event_ai.timers[0] == 11_000
    end

    test "movement roots from stun or logout do not fire victim-rooted events" do
      target = Guid.from_low_guid(:player, 3)
      rooted = event(:victim_rooted, param1: 10_000, param2: 10_000, repeatable?: true)
      mob = mob(events: [rooted], in_combat: true)
      mob = %{mob | unit: %{mob.unit | target: target}}
      context = target_context(mob, target, %{rooted?: true, root_aura?: false})

      {mob, blackboard} = EventAI.tick(mob, Blackboard.new(), 1_000, context)

      assert mob.internal.events == []
      refute Map.has_key?(blackboard.event_ai.timers, 0)
    end

    test "fires target-mana events from immutable perception" do
      target = Guid.from_low_guid(:player, 3)
      mob = mob(events: [event(:target_mana, param1: 25, param2: 10)], in_combat: true)
      mob = %{mob | unit: %{mob.unit | target: target}}
      context = target_context(mob, target, %{mana_pct: 20})

      {mob, _blackboard} = EventAI.tick(mob, Blackboard.new(), 1_000, context)

      assert [%Effects.MonsterTalk{}] = mob.internal.events
    end

    test "fires out-of-combat line-of-sight events for nearby units" do
      player = Guid.from_low_guid(:player, 3)
      mob = mob(events: [event(:ooc_los, param1: 0, param2: 20, param3: 5_000, param4: 5_000)])
      nearby = %{mobs: [], players: [{player, 5.0}], game_objects: []}
      context = target_context(mob, player, %{}, nearby: nearby)

      {mob, _blackboard} = EventAI.tick(mob, Blackboard.new(), 1_000, context)

      assert [%Effects.MonsterTalk{target_guid: ^player}] = mob.internal.events
    end

    test "checks out-of-combat line-of-sight conditions against each unit in sight" do
      questing = Guid.from_low_guid(:player, Unique.integer())
      passing = Guid.from_low_guid(:player, Unique.integer())
      condition = %Condition{type: :quest_taken, value1: 5_216, value2: 1}
      mob = mob(events: [event(:ooc_los, param1: 0, param2: 40, param3: 5_000, param4: 5_000, condition: condition)])
      quest_log = %{0 => %QuestLog.Entry{quest_id: 5_216, status: :incomplete}}

      players = [
        {passing, 5.0, %Subject{guid: passing, kind: :player, quest_log: %{}}},
        {questing, 30.0, %Subject{guid: questing, kind: :player, quest_log: quest_log}}
      ]

      {fired, _blackboard} = EventAI.tick(mob, Blackboard.new(), 1_000, sighting_context(mob, players))
      assert [%Effects.MonsterTalk{target_guid: ^questing}] = fired.internal.events

      {unchanged, _blackboard} =
        EventAI.tick(mob, Blackboard.new(), 1_000, sighting_context(mob, Enum.take(players, 1)))

      assert unchanged.internal.events == []
    end

    test "finds friendly crowd control and missing buffs" do
      crowd_control = event(:friendly_is_cc, param2: 30)
      missing_buff = event(:friendly_missing_buff, param1: 27_995, param2: 30)
      mob = mob(events: [crowd_control, missing_buff], in_combat: true)
      holder = %Holder{spell: %Spell{id: 12}, auras: [%AuraCore{type: :mod_stun}]}
      mob = %{mob | unit: %{mob.unit | auras: [holder]}}

      {mob, _blackboard} = EventAI.tick(mob, Blackboard.new(), 1_000)

      assert [%Effects.MonsterTalk{}, %Effects.MonsterTalk{}] = mob.internal.events
    end
  end

  describe "ooc_los_radius/3" do
    test "is the widest ready out-of-combat line-of-sight range" do
      mob = mob(events: [event(:ooc_los, param2: 20), event(:ooc_los, param2: 35), event(:timer_ooc)])

      assert EventAI.ooc_los_radius(mob, Blackboard.new(), 1_000) == 35.0
      assert EventAI.ooc_los_radius(mob(events: []), Blackboard.new(), 1_000) == 0.0
    end

    test "is zero in combat or while the event is on cooldown" do
      player = Guid.from_low_guid(:player, 3)
      mob = mob(events: [event(:ooc_los, param2: 20, param3: 5_000, param4: 5_000, repeatable?: true)])
      fighting = %{mob | internal: %{mob.internal | in_combat: true}}
      assert EventAI.ooc_los_radius(fighting, Blackboard.new(), 1_000) == 0.0

      nearby = %{mobs: [], players: [{player, 5.0}], game_objects: []}
      {_mob, blackboard} = EventAI.tick(mob, Blackboard.new(), 1_000, target_context(mob, player, %{}, nearby: nearby))

      assert EventAI.ooc_los_radius(mob, blackboard, 2_000) == 0.0
      assert EventAI.ooc_los_radius(mob, blackboard, 7_000) == 20.0
    end
  end

  describe "ooc_timer_delay/3" do
    test "polls ready friendly missing-buff events at the EventAI cadence" do
      mob = mob(events: [event(:friendly_missing_buff, param1: 27_995, param2: 30)])

      assert EventAI.ooc_timer_delay(mob, Blackboard.new(), 1_000) == EventAI.tick_ms()
      assert EventAI.ooc_timer_delay(mob(events: [event(:ooc_los, param2: 20)]), Blackboard.new(), 1_000) == nil
    end
  end

  describe "specialize/1" do
    test "drops events the spawn's gates rule out and strips gates it always passes" do
      emoters = %Condition{
        type: :or,
        children: [%Condition{type: :db_guid, value1: 80_152}, %Condition{type: :db_guid, value1: 80_151}]
      }

      level = %Condition{entry: 7, type: :level, value1: 20, value2: 0}
      guarded = %Condition{type: :and, children: [%Condition{type: :db_guid, value1: 99}, level]}
      events = [event(:aggro), event(:timer_ooc, condition: emoters), event(:spawned, condition: guarded)]

      assert [%AIEvent{event_type: :aggro}, %AIEvent{event_type: :spawned, condition: condition}] =
               EventAI.specialize(mob(events: events, db_guid: 99)).internal.creature.ai_events

      assert %Condition{type: :and, children: [^level]} = condition

      assert [%AIEvent{event_type: :aggro}, %AIEvent{event_type: :timer_ooc, condition: nil}] =
               EventAI.specialize(mob(events: events, db_guid: 80_151)).internal.creature.ai_events
    end

    test "an idle creature ruled out of its only out-of-combat timer schedules no check" do
      emote = event(:timer_ooc, condition: %Condition{type: :db_guid, value1: 80_152}, repeatable?: true)
      mob = mob(events: [event(:aggro), emote], db_guid: 99)

      specialized = EventAI.specialize(mob)
      {_mob, blackboard} = EventAI.on_spawned(mob, Blackboard.new(), 0)
      {_specialized, specialized_blackboard} = EventAI.on_spawned(specialized, Blackboard.new(), 0)

      assert EventAI.ooc_timer_delay(mob, blackboard, 100_000) == 1
      assert EventAI.ooc_timer_delay(specialized, specialized_blackboard, 100_000) == nil
    end
  end

  describe "enter_combat/4" do
    test "fires aggro events and re-enables fired events" do
      enemy = Guid.from_low_guid(:player, 3)
      mob = mob(events: [event(:aggro), event(:spawned)])

      {mob, blackboard} = EventAI.on_spawned(mob, Blackboard.new(), 0)
      assert [%Effects.MonsterTalk{}] = mob.internal.events
      mob = clear_events(mob)

      {mob, blackboard} = EventAI.enter_combat(mob, blackboard, enemy, 100)
      assert [%Effects.MonsterTalk{}] = mob.internal.events
      assert blackboard.event_ai.disabled == MapSet.new([0])

      mob = clear_events(mob)
      {mob, _blackboard} = EventAI.on_spawned(mob, blackboard, 200)
      assert [%Effects.MonsterTalk{}] = mob.internal.events
    end

    test "rolls in-combat timers from their initial params" do
      enemy = Guid.from_low_guid(:player, 3)

      mob =
        mob(
          events: [event(:timer_in_combat, param1: 2_000, param2: 2_000, param3: 0, param4: 0, repeatable?: true)],
          in_combat: true
        )

      {mob, blackboard} = EventAI.enter_combat(mob, Blackboard.new(), enemy, 0)
      assert mob.internal.events == []

      {mob, blackboard} = EventAI.tick(mob, blackboard, 1_000)
      assert mob.internal.events == []

      blackboard = Blackboard.reset_deadline(blackboard, :next_eventai_at)
      {mob, _blackboard} = EventAI.tick(mob, blackboard, 2_100)
      assert [%Effects.MonsterTalk{}] = mob.internal.events
    end
  end

  describe "on_evade/3" do
    test "fires evade events and re-initializes out-of-combat timers" do
      mob =
        mob(
          events: [
            event(:evade),
            event(:timer_ooc, param1: 1_000, param2: 1_000, param3: 0, param4: 0, repeatable?: true)
          ]
        )

      {mob, blackboard} = EventAI.on_spawned(mob, Blackboard.new(), 0)
      {mob, blackboard} = EventAI.on_evade(mob, blackboard, 10_000)

      assert [%Effects.MonsterTalk{}] = mob.internal.events
      assert blackboard.event_ai.timers[1] == 11_000
      mob = clear_events(mob)

      blackboard = Blackboard.reset_deadline(blackboard, :next_eventai_at)
      {mob, _blackboard} = EventAI.tick(mob, blackboard, 11_100)
      assert [%Effects.MonsterTalk{}] = mob.internal.events
    end
  end

  describe "on_spell_hit/5" do
    test "matches the spell id filter" do
      caster = Guid.from_low_guid(:player, 3)
      mob = mob(events: [event(:hit_by_spell, param1: 116)])

      {mob, blackboard} = EventAI.on_spell_hit(mob, Blackboard.new(), caster, 133, 0)
      assert mob.internal.events == []

      {mob, _blackboard} = EventAI.on_spell_hit(mob, blackboard, caster, 116, 0)
      assert [%Effects.MonsterTalk{target_guid: ^caster}] = mob.internal.events
    end
  end

  describe "on_script_event/6" do
    test "matches the event id and data" do
      event = event(:script_event, param1: 5862, param2: 1)
      mob = mob(events: [event])

      {mob, blackboard} = EventAI.on_script_event(mob, Blackboard.new(), 5862, 2, 0, Context.new(0))
      assert mob.internal.events == []

      {mob, _blackboard} = EventAI.on_script_event(mob, blackboard, 5862, 1, 0, Context.new(0))
      assert [%Effects.MonsterTalk{}] = mob.internal.events
    end

    test "uses the supplied action invoker" do
      invoker = Guid.from_low_guid(:player, 9)
      mob = mob(events: [event(:script_event, param1: 5862, param2: 1)])

      {mob, _blackboard} =
        EventAI.on_script_event(mob, Blackboard.new(), 5862, 1, invoker, 0, Context.new(0))

      assert [%Effects.MonsterTalk{target_guid: ^invoker}] = mob.internal.events
    end
  end

  describe "on_receive_emote/6" do
    test "matches the text emote and preserves the player as action invoker" do
      player = Guid.from_low_guid(:player, 3)
      mob = mob(events: [event(:receive_emote, param1: 78)])

      {mob, blackboard} = EventAI.on_receive_emote(mob, Blackboard.new(), player, 101, 0, Context.new(0))
      assert mob.internal.events == []

      {mob, _blackboard} = EventAI.on_receive_emote(mob, blackboard, player, 78, 0, Context.new(0))
      assert [%Effects.MonsterTalk{target_guid: ^player}] = mob.internal.events
    end
  end

  describe "on_spell_hit_target/7" do
    test "matches spell and school while preserving the hit target" do
      target = Guid.from_low_guid(:player, 3)
      mob = mob(events: [event(:spell_hit_target, param1: 14_291, param2: 0x7F)])

      {mob, _blackboard} =
        EventAI.on_spell_hit_target(mob, Blackboard.new(), target, 14_291, 0x04, 0, Context.new(0))

      assert [%Effects.MonsterTalk{target_guid: ^target}] = mob.internal.events
    end
  end

  describe "on_kill/4" do
    test "skips player-only kill events for creature victims" do
      mob_victim = Guid.from_low_guid(:mob, 90, 2)
      player_victim = Guid.from_low_guid(:player, 3)
      mob = mob(events: [event(:kill, param3: 1, repeatable?: true)])

      {mob, blackboard} = EventAI.on_kill(mob, Blackboard.new(), mob_victim, 0)
      assert mob.internal.events == []

      {mob, _blackboard} = EventAI.on_kill(mob, blackboard, player_victim, 0)
      assert [%Effects.MonsterTalk{}] = mob.internal.events
    end
  end

  describe "negative monotonic now (regression)" do
    # BEAM monotonic time is negative on many systems; timerless timed events and
    # all edge events default to a nil timer and must still be considered "due".
    @negative_now -576_458_921_014

    test "hp event fires at low health with a negative now" do
      mob = mob(events: [event(:hp, param1: 15, param2: 0)], in_combat: true, health: 10)

      {mob, _blackboard} = EventAI.tick(mob, Blackboard.new(), @negative_now)

      assert [%Effects.MonsterTalk{}] = mob.internal.events
    end

    test "aggro edge event fires on combat entry with a negative now" do
      enemy = Guid.from_low_guid(:player, 3)
      mob = mob(events: [event(:aggro)])

      {mob, _blackboard} = EventAI.enter_combat(mob, Blackboard.new(), enemy, @negative_now)

      assert [%Effects.MonsterTalk{}] = mob.internal.events
    end

    test "spawned edge event fires with a negative now" do
      mob = mob(events: [event(:spawned)])

      {mob, _blackboard} = EventAI.on_spawned(mob, Blackboard.new(), @negative_now)

      assert [%Effects.MonsterTalk{}] = mob.internal.events
    end
  end

  defp event(event_type, opts \\ []) do
    %AIEvent{
      id: Unique.integer(),
      event_type: event_type,
      chance: 100,
      repeatable?: Keyword.get(opts, :repeatable?, false),
      inverse_phase_mask: Keyword.get(opts, :inverse_phase_mask, 0),
      param1: Keyword.get(opts, :param1, 0),
      param2: Keyword.get(opts, :param2, 0),
      param3: Keyword.get(opts, :param3, 0),
      param4: Keyword.get(opts, :param4, 0),
      condition: Keyword.get(opts, :condition),
      actions: [[@talk_step]]
    }
  end

  defp summon_event(type, entry) do
    %SummonEvent{
      event: type,
      entry: entry,
      world: WorldRef.open(0),
      observation: %Observation{guid: Guid.from_low_guid(:mob, entry, 2)}
    }
  end

  defp mob(opts) do
    health = Keyword.get(opts, :health, 100)

    %Mob{
      object: %Object{guid: Guid.from_low_guid(:mob, 589, 1), entry: 589},
      unit: %Unit{health: health, max_health: 100, level: 14, target: Keyword.get(opts, :target, 0), auras: []},
      movement_block: %MovementBlock{position: {0.0, 0.0, 0.0, 0.0}},
      internal: %Internal{
        world: Keyword.get(opts, :world, %WorldRef{map_id: 0}),
        name: "Defias Pillager",
        in_combat: Keyword.get(opts, :in_combat, false),
        creature: %Creature{ai_events: Keyword.fetch!(opts, :events), db_guid: Keyword.get(opts, :db_guid)},
        spellbook: %{}
      }
    }
  end

  defp clear_events(%Mob{internal: %Internal{} = internal} = mob) do
    %{mob | internal: %{internal | events: []}}
  end

  defp target_context(mob, target, target_metadata, opts \\ []) do
    source = mob.object.guid

    observations = %{
      source => %Observation{guid: source, metadata: %{}},
      target => %Observation{guid: target, metadata: target_metadata, distance: 5.0}
    }

    nearby = Keyword.get(opts, :nearby, %{mobs: [], players: [], game_objects: []})
    perception = Perception.new(1_000, nil, observations, nearby)
    Context.new(1_000, perception: perception)
  end

  defp sighting_context(mob, players) do
    source = mob.object.guid

    observations =
      Map.new(players, fn {guid, distance, subject} ->
        {guid, %Observation{guid: guid, metadata: %{condition_subject: subject}, distance: distance}}
      end)

    nearby = %{mobs: [], players: Enum.map(players, fn {guid, distance, _subject} -> {guid, distance} end)}
    observations = Map.put(observations, source, %Observation{guid: source, metadata: %{}})
    Context.new(1_000, perception: Perception.new(1_000, nil, observations, Map.put(nearby, :game_objects, [])))
  end
end
