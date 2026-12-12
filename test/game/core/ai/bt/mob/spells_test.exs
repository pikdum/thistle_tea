defmodule ThistleTea.Game.Core.AI.BT.Mob.SpellsTest do
  use ExUnit.Case, async: false

  alias ThistleTea.Game.Core.AI.BT.Blackboard
  alias ThistleTea.Game.Core.AI.BT.Context
  alias ThistleTea.Game.Core.AI.BT.Context.Perception
  alias ThistleTea.Game.Core.AI.BT.Context.Perception.Observation
  alias ThistleTea.Game.Core.AI.BT.Mob.Spells, as: MobSpells
  alias ThistleTea.Game.Core.AI.CreatureSpell
  alias ThistleTea.Game.Core.AI.ScriptStep
  alias ThistleTea.Game.Core.Aura
  alias ThistleTea.Game.Core.Aura.Holder
  alias ThistleTea.Game.Core.Combat.FactionTemplate
  alias ThistleTea.Game.Core.Effects
  alias ThistleTea.Game.Core.Entity.Component.Internal
  alias ThistleTea.Game.Core.Entity.Component.Internal.Creature
  alias ThistleTea.Game.Core.Entity.Component.MovementBlock
  alias ThistleTea.Game.Core.Entity.Component.Object
  alias ThistleTea.Game.Core.Entity.Component.Unit
  alias ThistleTea.Game.Core.Entity.Mob
  alias ThistleTea.Game.Core.Entity.TargetRef
  alias ThistleTea.Game.Core.Guid
  alias ThistleTea.Game.Core.Spell
  alias ThistleTea.Game.Core.Spell.Cast
  alias ThistleTea.Game.Core.Spell.Casting
  alias ThistleTea.Game.Core.Spell.Cooldowns
  alias ThistleTea.Game.Core.Spell.Effect
  alias ThistleTea.Game.Core.Spell.SpellEffect
  alias ThistleTea.Game.Core.Spell.Target
  alias ThistleTea.Game.Core.WorldRef
  alias ThistleTea.Game.World.Entity.AIEnvironment
  alias ThistleTea.Game.World.Entity.Mob, as: MobServer
  alias ThistleTea.Game.World.Metadata
  alias ThistleTea.Game.World.SpatialHash
  alias ThistleTea.Game.World.Spell.SpellRequirements
  alias ThistleTea.Test.Unique

  defp context(state), do: AIEnvironment.context(state, 1_000)

  describe "flags_allow?/4" do
    test "auto-repeat counts for spell lists and still requires other flags to pass" do
      target = hostile_player(20.0)
      state = fixture_mob([]) |> with_target(target)
      entry = entry(Unique.integer(), cast_flags: MapSet.new([:target_casting]))
      Metadata.update(target, %{spell_activity: :auto_repeat})
      context = context(state)
      assert MobSpells.flags_allow?(state, entry, target, context)
      melee = %{entry | cast_flags: MapSet.put(entry.cast_flags, :only_in_melee)}
      refute MobSpells.flags_allow?(state, melee, target, context)
    end

    test "aura_not_present checks another unit's current auras" do
      state = fixture_mob(spells: [], spellbook: %{})
      target = Guid.from_low_guid(:mob, 12_099, Unique.integer())
      spell_id = Unique.integer()
      entry = entry(spell_id, cast_flags: MapSet.new([:aura_not_present]))

      for {stacks, allowed?} <- [{%{spell_id => 1}, false}, {%{spell_id => 0}, true}, {%{}, true}] do
        observation = %Observation{guid: target, metadata: %{aura_stacks: stacks}}
        perception = Perception.new(1_000, nil, %{target => observation}, %{})
        assert MobSpells.flags_allow?(state, entry, target, Context.new(1_000, perception: perception)) == allowed?
      end
    end

    test "a missing self buff still respects the melee-only flag" do
      state = fixture_mob(spells: [], spellbook: %{})
      entry = entry(Unique.integer(), cast_flags: MapSet.new([:aura_not_present, :only_in_melee]))
      refute MobSpells.flags_allow?(state, entry, state.object.guid, Context.new(1_000))
    end
  end

  describe "try_cast/3" do
    test "Counterspell waits for an active cast and interrupts it on delivery" do
      target = fixture_mob([])
      target_guid = target.object.guid
      Metadata.update(target_guid, %{faction_template: alliance()})
      SpatialHash.update(:mobs, target_guid, 0, 20.0, 0.0, 0.0)
      on_exit(fn -> SpatialHash.remove(:mobs, target_guid) end)

      counterspell = %Spell{
        id: 15_122,
        school: :arcane,
        cast_time_ms: 0,
        duration_ms: 5_000,
        range_yards: 30.0,
        effects: [%Effect{index: 0, type: :interrupt_cast, implicit_target_a: :target_enemy}]
      }

      entry = entry(counterspell.id, cast_flags: MapSet.new([:target_casting]))
      state = fixture_mob(spells: [entry], spellbook: %{counterspell.id => counterspell}) |> with_target(target_guid)
      assert {:failure, idle, _} = MobSpells.try_cast(state, Blackboard.new(), context(state))
      assert idle.internal.events == []

      spell = %{fireball() | prevention_type: 1, interrupt_flags: 2}
      cast = Cast.new(spell, Target.unit(state.object.guid), 500)
      target = %{target | internal: %{target.internal | casting: cast}}
      {:noreply, target} = MobServer.handle_continue(:maybe_broadcast, target)
      if target.internal.ai_tick_ref, do: Process.cancel_timer(target.internal.ai_tick_ref)

      {_, reacted, _} = MobSpells.try_cast(state, Blackboard.new(), context(state))
      counter = reacted.internal.casting
      assert %Cast{spell: ^counterspell} = counter
      requirements = SpellRequirements.resolve(reacted, counter.spell, counter.targets)
      launched = Casting.resolve_requirements(reacted, counter, requirements, 1_000)
      delivery = Enum.find(launched.internal.events, &is_struct(&1, Effects.DeliverSpell))
      assert %Effects.DeliverSpell{target_guid: ^target_guid} = delivery

      {interrupted, _} = SpellEffect.receive(target, delivery.cast_context, delivery.spell, 1_000)
      assert interrupted.internal.casting == nil
      assert Cooldowns.school_locked?(interrupted, Spell.school_mask(:fire), 5_999)
    end

    test "pet autocast toggles preserve the indices of delayed spells" do
      first = %{instant_self_buff() | id: 1}
      second = %{instant_self_buff() | id: 2}

      state =
        fixture_mob(
          spells: [entry(1, cast_target: :self), entry(2, cast_target: :self)],
          spellbook: %{1 => first, 2 => second}
        )

      state = %{state | internal: %{state.internal | pet: %Internal.Pet{autocast: MapSet.new([2])}}}
      memory = %Blackboard{spells: %Blackboard.Spells{timers: %{0 => 1_000, 1 => 5_000}}}
      assert {:failure, unchanged, memory} = MobSpells.try_cast(state, memory, context(state))
      assert unchanged.internal.events == []
      assert memory.spells.timers == %{0 => 1_000, 1 => 5_000}
    end

    test "idle pets skip unavailable self buffs and cast the next eligible spell" do
      first = %{instant_self_buff() | id: 1, recovery_time_ms: 10_000}
      second = %{instant_self_buff() | id: 2}

      state =
        fixture_mob(
          spells: [entry(1, cast_target: :self), entry(2, cast_target: :self)],
          spellbook: %{1 => first, 2 => second}
        )

      state = %{
        state
        | internal: %{state.internal | in_combat: false, pet: %Internal.Pet{autocast: MapSet.new([1, 2])}}
      }

      state = Cooldowns.start(state, first, 500)
      assert {:failure, casted, _memory} = MobSpells.try_cast(state, Blackboard.new(), context(state), self_only?: true)
      assert Enum.any?(casted.internal.events, &match?(%Effects.SpellStart{spell_id: 2}, &1))
      refute Enum.any?(casted.internal.events, &match?(%Effects.SpellStart{spell_id: 1}, &1))
    end

    test "manual commands can cast a buff that autocast reserves for combat" do
      spell = %{instant_self_buff() | duration_ms: 15_000, recovery_time_ms: 30_000}
      entry = entry(spell.id, cast_target: :self)
      state = fixture_mob(spells: [entry], spellbook: %{spell.id => spell})

      state = %{
        state
        | internal: %{state.internal | in_combat: false, pet: %Internal.Pet{autocast: MapSet.new([spell.id])}}
      }

      assert {:failure, unchanged, _memory} = MobSpells.try_cast(state, Blackboard.new(), context(state))
      assert unchanged.internal.events == []

      assert {:ok, {casted, _memory}} =
               MobSpells.attempt_commanded_cast(state, Blackboard.new(), entry, state.object.guid, context(state))

      assert Enum.any?(casted.internal.events, &is_struct(&1, Effects.SpellStart))
    end

    test "instant casts preserve swing resets alongside spell-list timers" do
      spell = %{instant_self_buff() | interrupt_flags: 8}
      entry = entry(spell.id, cast_target: :self, delay_repeat_min_ms: 4_000, delay_repeat_max_ms: 4_000)
      state = fixture_mob(spells: [entry], spellbook: %{spell.id => spell})
      blackboard = Blackboard.new() |> Blackboard.put_next_at(:next_attack_at, 200, 1_000)

      assert {:failure, state, blackboard} = MobSpells.try_cast(state, blackboard, context(state))
      assert blackboard.combat.next_attack_at == 3_000
      assert blackboard.spells.timers == %{0 => 5_000}
      assert blackboard.spells.next_list_at == 2_200
      assert state.internal.blackboard == blackboard
    end

    test "initializes spell timers from initial delays without casting" do
      spell = fireball()
      entry = entry(spell.id, delay_initial_min_ms: 5_000, delay_initial_max_ms: 5_000)
      state = fixture_mob(spells: [entry], spellbook: %{spell.id => spell})

      assert {:failure, ^state, blackboard} = MobSpells.try_cast(state, %Blackboard{}, context(state))
      assert blackboard.spells.timers == %{0 => 6_000}
      assert blackboard.spells.next_list_at == 2_200
    end

    test "respects the list tick cadence" do
      spell = fireball()
      entry = entry(spell.id)
      state = fixture_mob(spells: [entry], spellbook: %{spell.id => spell})

      blackboard = %Blackboard{
        spells: %Blackboard.Spells{timers: %{0 => 0}, next_list_at: 2_200}
      }

      assert {:failure, ^state, ^blackboard} = MobSpells.try_cast(state, blackboard, context(state))
    end

    test "casts a ready spell at the current victim" do
      target_guid = hostile_player(30.0)
      spell = fireball()
      entry = entry(spell.id, delay_repeat_min_ms: 2_000, delay_repeat_max_ms: 2_000)

      state =
        fixture_mob(spells: [entry], spellbook: %{spell.id => spell})
        |> with_target(target_guid)

      assert {{:running, 3_000, :casting}, state, blackboard} = MobSpells.try_cast(state, %Blackboard{}, context(state))

      assert %{spell: %Spell{id: 20_793}} = state.internal.casting
      assert blackboard.spells.timers == %{0 => 3_000}
      assert Enum.any?(state.internal.events, &match?(%Effects.SpellStart{spell_id: 20_793}, &1))
    end

    test "runs the entry's spell script once the cast starts" do
      target_guid = hostile_player(30.0)
      spell = fireball()
      script = [%ScriptStep{script_id: 21_147, command: :emote, datalong: 15}]

      for {range, emotes?} <- [{30.0, true}, {100.0, false}] do
        state =
          fixture_mob(spells: [entry(spell.id, script_id: 21_147, script: script)], spellbook: %{spell.id => spell})
          |> with_target(if range == 30.0, do: target_guid, else: hostile_player(range))

        {_status, state, _blackboard} = MobSpells.try_cast(state, %Blackboard{}, context(state))
        assert Enum.any?(state.internal.events, &match?(%Effects.Emote{emote_id: 15}, &1)) == emotes?
      end
    end

    test "skips casting when the target is out of range" do
      target_guid = hostile_player(100.0)
      spell = fireball()
      entry = entry(spell.id)

      state =
        fixture_mob(spells: [entry], spellbook: %{spell.id => spell})
        |> with_target(target_guid)

      assert {:failure, state, _blackboard} = MobSpells.try_cast(state, %Blackboard{}, context(state))
      assert state.internal.casting == nil
      assert state.internal.events == []
    end

    test "completes an instant self-cast immediately" do
      spell = instant_self_buff()
      entry = entry(spell.id, cast_target: :self)
      state = fixture_mob(spells: [entry], spellbook: %{spell.id => spell})

      assert {:failure, state, _blackboard} = MobSpells.try_cast(state, %Blackboard{}, context(state))
      assert state.internal.casting == nil
      assert Enum.any?(state.internal.events, &match?(%Effects.SpellStart{}, &1))
      assert Enum.any?(state.internal.events, &match?(%Effects.SpellGo{}, &1))
    end

    test "halts an in-flight move and faces the victim before a timed cast" do
      target_guid = hostile_player(20.0)
      spell = fireball()
      entry = entry(spell.id)

      state =
        fixture_mob(
          spells: [entry],
          spellbook: %{spell.id => spell},
          start_time: 0,
          duration: 10_000,
          spline_nodes: [{50.0, 0.0, 0.0}]
        )
        |> with_target(target_guid)

      assert {{:running, 3_000, :casting}, state, _blackboard} =
               MobSpells.try_cast(state, %Blackboard{}, context(state))

      assert state.movement_block.spline_nodes == []
      assert Enum.any?(state.internal.events, &match?(%Effects.MovementStopped{}, &1))
      {mx, my, _z, orientation} = state.movement_block.position
      assert_in_delta orientation, :math.atan2(0.0 - my, 20.0 - mx), 0.0001
    end

    test "probability failure resets the repeat timer without casting" do
      :rand.seed(:exsss, {1, 1, 1})

      target_guid = hostile_player(20.0)
      spell = fireball()

      entry =
        entry(spell.id,
          probability: 5,
          delay_repeat_min_ms: 8_000,
          delay_repeat_max_ms: 8_000
        )

      state =
        fixture_mob(spells: [entry], spellbook: %{spell.id => spell})
        |> with_target(target_guid)

      assert {:failure, state, blackboard} = MobSpells.try_cast(state, %Blackboard{}, context(state))
      assert state.internal.casting == nil
      assert blackboard.spells.timers == %{0 => 9_000}
    end

    test "skips a not-in-melee spell when the target is adjacent" do
      target_guid = hostile_player(1.0)
      spell = fireball()
      entry = entry(spell.id, cast_flags: MapSet.new([:not_in_melee]))

      state =
        fixture_mob(spells: [entry], spellbook: %{spell.id => spell})
        |> with_target(target_guid)

      assert {:failure, state, _blackboard} = MobSpells.try_cast(state, %Blackboard{}, context(state))
      assert state.internal.casting == nil
    end

    test "skips a self buff already present via aura_not_present" do
      spell = instant_self_buff()
      entry = entry(spell.id, cast_target: :self, cast_flags: MapSet.new([:aura_not_present]))

      state =
        fixture_mob(spells: [entry], spellbook: %{spell.id => spell})
        |> with_aura(spell)

      assert {:failure, state, _blackboard} = MobSpells.try_cast(state, %Blackboard{}, context(state))
      assert state.internal.events == []
    end
  end

  describe "attempt_commanded_cast/5" do
    test "instant attack cancellation survives the commanded cast handoff" do
      spell = %{instant_self_buff() | attributes: MapSet.new([:cancels_auto_attack_combat])}
      entry = entry(spell.id, cast_target: :self)
      state = fixture_mob(spells: [entry], spellbook: %{spell.id => spell}) |> with_target(42)

      blackboard =
        Blackboard.new()
        |> Blackboard.enable_auto_attack(%TargetRef{guid: 42})
        |> Blackboard.put_next_at(:next_attack_at, 700, 1_000)

      assert {:ok, {finished, memory}} =
               MobSpells.attempt_commanded_cast(state, blackboard, entry, state.object.guid, context(state))

      assert finished.unit.target == 0
      refute memory.combat.auto_attacking
      assert memory.combat.next_attack_at == 1_700
      assert finished.internal.blackboard == memory
    end

    test "positional casts use the target facing from the supplied observation" do
      target_guid = hostile_player(3.0)
      spell = %{fireball() | attributes: MapSet.new([:from_behind])}
      entry = entry(spell.id)
      state = fixture_mob(spellbook: %{spell.id => spell}) |> with_target(target_guid)
      Metadata.update(target_guid, %{orientation: 0.0})
      behind = context(state)
      Metadata.update(target_guid, %{orientation: :math.pi()})
      facing = context(state)

      assert {:error, :not_behind} =
               MobSpells.attempt_commanded_cast(state, Blackboard.new(), entry, target_guid, facing)

      assert {:ok, {casted, _}} =
               MobSpells.attempt_commanded_cast(state, Blackboard.new(), entry, target_guid, behind)

      assert casted.internal.casting.spell.id == spell.id
      assert Enum.any?(casted.internal.events, &is_struct(&1, Effects.SpellStart))
    end

    test "requires stealth before admitting an opener and consumes it during preparation" do
      target_guid = hostile_player(20.0)
      spell = %{fireball() | attributes: MapSet.new([:only_stealthed])}
      entry = entry(spell.id, cast_target: :victim)
      state = fixture_mob(spellbook: %{spell.id => spell}) |> with_target(target_guid)

      assert {:error, :only_stealthed} =
               MobSpells.attempt_commanded_cast(state, %Blackboard{}, entry, target_guid, context(state))

      stealth = %Holder{
        spell: %Spell{id: 1784, aura_interrupt_flags: 0x3C07},
        auras: [%Aura{type: :mod_stealth}]
      }

      state = %{state | unit: %{state.unit | auras: [stealth]}}

      assert {:ok, {preparing, _blackboard}} =
               MobSpells.attempt_commanded_cast(state, %Blackboard{}, entry, target_guid, context(state))

      assert preparing.internal.casting.spell == spell
      assert preparing.unit.auras == []
    end

    test "starts the cast when validation passes" do
      target_guid = hostile_player(20.0)
      spell = fireball()
      entry = entry(spell.id, cast_target: :victim)
      state = fixture_mob(spellbook: %{spell.id => spell}) |> with_target(target_guid)

      assert {:ok, {state, %Blackboard{}}} =
               MobSpells.attempt_commanded_cast(state, %Blackboard{}, entry, target_guid, context(state))

      assert %{spell: %Spell{id: 20_793}} = state.internal.casting
    end

    test "returns the cast validation failure reason" do
      target_guid = hostile_player(100.0)
      spell = fireball()
      entry = entry(spell.id, cast_target: :victim)
      state = fixture_mob(spellbook: %{spell.id => spell}) |> with_target(target_guid)

      assert {:error, :out_of_range} =
               MobSpells.attempt_commanded_cast(state, %Blackboard{}, entry, target_guid, context(state))
    end

    test "rejects targets outside the spell's creature type mask" do
      target_guid = hostile_player(10.0)
      spell = %{fireball() | target_creature_type_mask: 0x40}
      entry = entry(spell.id, cast_target: :victim)
      state = fixture_mob(spellbook: %{spell.id => spell}) |> with_target(target_guid)

      assert {:error, :bad_targets} =
               MobSpells.attempt_commanded_cast(state, %Blackboard{}, entry, target_guid, context(state))
    end
  end

  describe "main-ranged stance" do
    test "a successful main-ranged cast disables combat movement and stops melee" do
      target_guid = hostile_player(25.0)
      spell = fireball()
      entry = entry(spell.id, cast_flags: MapSet.new([:main_ranged]))

      state =
        fixture_mob(spells: [entry], spellbook: %{spell.id => spell})
        |> with_target(target_guid)

      blackboard = %Blackboard{combat: %Blackboard.Combat{attack_started: true}}

      assert {{:running, 3_000, :casting}, state, blackboard} = MobSpells.try_cast(state, blackboard, context(state))

      refute Blackboard.combat_movement?(blackboard, state)
      refute Blackboard.melee_enabled?(blackboard, state)
      refute blackboard.combat.attack_started
      assert Enum.any?(state.internal.events, &match?(%Effects.AttackStop{}, &1))
      assert MobSpells.holding_ranged?(state, blackboard)
    end

    test "a failed main-ranged attempt re-enables combat movement" do
      target_guid = hostile_player(100.0)
      spell = fireball()
      entry = entry(spell.id, cast_flags: MapSet.new([:main_ranged]))

      state =
        fixture_mob(spells: [entry], spellbook: %{spell.id => spell})
        |> with_target(target_guid)

      blackboard = %Blackboard{
        spells: %Blackboard.Spells{timers: %{0 => 0}, combat_movement: false}
      }

      assert {:failure, state, blackboard} = MobSpells.try_cast(state, blackboard, context(state))
      assert state.internal.casting == nil
      assert Blackboard.combat_movement?(blackboard, state)
      assert Blackboard.melee_enabled?(blackboard, state)
      refute MobSpells.holding_ranged?(state, blackboard)
    end
  end

  describe "friendly-injured heal targeting" do
    test "casts the heal at the most injured nearby in-combat friendly" do
      _mild = injured_ally(10.0, 40)
      worst = injured_ally(12.0, 20)
      spell = quick_heal()
      entry = entry(spell.id, cast_target: :friendly_injured)
      state = fixture_mob(spells: [entry], spellbook: %{spell.id => spell})

      assert {{:running, 2_000, :casting}, state, _blackboard} =
               MobSpells.try_cast(state, %Blackboard{}, context(state))

      assert Target.unit_guid(state.internal.casting.targets) == worst
    end

    test "ignores allies above the injury threshold" do
      _healthy = injured_ally(10.0, 60)
      spell = quick_heal()
      entry = entry(spell.id, cast_target: :friendly_injured)
      state = fixture_mob(spells: [entry], spellbook: %{spell.id => spell})

      assert {:failure, state, _blackboard} = MobSpells.try_cast(state, %Blackboard{}, context(state))
      assert state.internal.casting == nil
    end

    test "clamps out-of-range param2 to the default threshold" do
      ally = injured_ally(10.0, 40)
      spell = quick_heal()
      entry = entry(spell.id, cast_target: :friendly_injured, target_param2: 4_979)
      state = fixture_mob(spells: [entry], spellbook: %{spell.id => spell})

      assert {{:running, 2_000, :casting}, state, _blackboard} =
               MobSpells.try_cast(state, %Blackboard{}, context(state))

      assert Target.unit_guid(state.internal.casting.targets) == ally
    end

    test "heals itself when it is the most injured candidate" do
      spell = quick_heal()
      entry = entry(spell.id, cast_target: :friendly_injured)
      state = fixture_mob(spells: [entry], spellbook: %{spell.id => spell}, health: 20)

      assert {{:running, 2_000, :casting}, state, _blackboard} =
               MobSpells.try_cast(state, %Blackboard{}, context(state))

      assert Target.unit_guid(state.internal.casting.targets) == state.object.guid
    end

    test "friendly_injured_except never targets the caster" do
      spell = quick_heal()
      entry = entry(spell.id, cast_target: :friendly_injured_except)
      state = fixture_mob(spells: [entry], spellbook: %{spell.id => spell}, health: 20)

      assert {:failure, state, _blackboard} = MobSpells.try_cast(state, %Blackboard{}, context(state))
      assert state.internal.casting == nil

      ally = injured_ally(10.0, 30)

      assert {{:running, 2_000, :casting}, state, _blackboard} =
               MobSpells.try_cast(state, %Blackboard{}, context(state))

      assert Target.unit_guid(state.internal.casting.targets) == ally
    end

    test "ignores out-of-combat friendlies" do
      _idle = injured_ally(10.0, 20, unit_flags: 0)
      spell = quick_heal()
      entry = entry(spell.id, cast_target: :friendly_injured)
      state = fixture_mob(spells: [entry], spellbook: %{spell.id => spell})

      assert {:failure, state, _blackboard} = MobSpells.try_cast(state, %Blackboard{}, context(state))
      assert state.internal.casting == nil
    end

    test "ignores injured hostiles" do
      _enemy = injured_ally(10.0, 20, faction_template: alliance())
      spell = quick_heal()
      entry = entry(spell.id, cast_target: :friendly_injured)
      state = fixture_mob(spells: [entry], spellbook: %{spell.id => spell})

      assert {:failure, state, _blackboard} = MobSpells.try_cast(state, %Blackboard{}, context(state))
      assert state.internal.casting == nil
    end

    test "search radius comes from target_param1 when set" do
      _far = injured_ally(25.0, 20)
      spell = quick_heal()
      entry = entry(spell.id, cast_target: :friendly_injured, target_param1: 10)
      state = fixture_mob(spells: [entry], spellbook: %{spell.id => spell})

      assert {:failure, state, _blackboard} = MobSpells.try_cast(state, %Blackboard{}, context(state))
      assert state.internal.casting == nil
    end
  end

  describe "hold_ranged_wait/3" do
    test "waits for the next list tick" do
      state = fixture_mob(spells: [entry(1)], spellbook: %{})

      blackboard = %Blackboard{
        spells: %Blackboard.Spells{next_list_at: 1_800, combat_movement: false}
      }

      assert {{:running, 800, :spell_list}, ^state, ^blackboard} =
               MobSpells.hold_ranged_wait(state, blackboard, context(state))
    end
  end

  describe "next_spell_delay/3" do
    test "returns the delay until the next list tick" do
      state = fixture_mob(spells: [entry(1)], spellbook: %{})
      blackboard = %Blackboard{spells: %Blackboard.Spells{next_list_at: 1_500}}

      assert MobSpells.next_spell_delay(state, blackboard, 1_000) == 500
    end

    test "is nil for mobs without a spell list" do
      state = fixture_mob(spells: [], spellbook: %{})

      assert MobSpells.next_spell_delay(state, %Blackboard{}, 1_000) == nil
    end
  end

  defp quick_heal do
    %Spell{
      id: 4_979,
      name: "Quick Heal",
      school: :holy,
      cast_time_ms: 2_000,
      range_yards: 40.0,
      mana_cost: 0,
      power_type: 0,
      attributes: MapSet.new(),
      effects: [
        %Effect{
          index: 0,
          type: :heal,
          base_points: 50,
          die_sides: 1,
          base_dice: 1,
          implicit_target_a: :target_ally
        }
      ]
    }
  end

  defp injured_ally(distance, health_pct, opts \\ []) do
    guid = Guid.from_low_guid(:mob, 590, Unique.integer())
    SpatialHash.update(:mobs, guid, 0, distance, 0.0, 0.0)

    Metadata.put(guid, %{
      alive?: Keyword.get(opts, :alive?, true),
      faction_template: Keyword.get(opts, :faction_template, defias()),
      unit_flags: Keyword.get(opts, :unit_flags, 0x00080000),
      level: 5,
      health_pct: health_pct,
      combat_reach: 1.5,
      attacker_count: 0
    })

    on_exit(fn ->
      SpatialHash.remove(:mobs, guid)
      Metadata.delete(guid)
    end)

    guid
  end

  defp fireball do
    %Spell{
      id: 20_793,
      name: "Fireball",
      school: :fire,
      cast_time_ms: 3_000,
      range_yards: 30.0,
      mana_cost: 0,
      power_type: 0,
      attributes: MapSet.new(),
      effects: [
        %Effect{
          index: 0,
          type: :school_damage,
          base_points: 20,
          die_sides: 1,
          base_dice: 1,
          implicit_target_a: :target_enemy
        }
      ]
    }
  end

  defp instant_self_buff do
    %Spell{
      id: 12_544,
      name: "Frost Armor",
      school: :frost,
      cast_time_ms: 0,
      range_yards: 0.0,
      mana_cost: 0,
      power_type: 0,
      attributes: MapSet.new(),
      effects: []
    }
  end

  defp entry(spell_id, overrides \\ []) do
    struct!(%CreatureSpell{spell_id: spell_id}, Map.new(overrides))
  end

  defp fixture_mob(opts) do
    guid = mob_guid()

    Metadata.put(guid, %{
      alive?: true,
      faction_template: defias(),
      unit_flags: 0,
      level: 5,
      attacker_count: 0
    })

    on_exit(fn -> Metadata.delete(guid) end)

    %Mob{
      object: %Object{guid: guid},
      unit: %Unit{
        level: 5,
        faction_template: 17,
        flags: 0,
        target: 0,
        health: Keyword.get(opts, :health, 100),
        max_health: 100,
        power1: 100,
        max_power1: 100
      },
      internal: %Internal{
        world: %WorldRef{map_id: 0},
        in_combat: true,
        spellbook: Keyword.get(opts, :spellbook, %{}),
        creature: %Creature{spells: Keyword.get(opts, :spells, [])},
        movement_start_time: Keyword.get(opts, :start_time),
        movement_start_position: {0.0, 0.0, 0.0}
      },
      movement_block: %MovementBlock{
        duration: Keyword.get(opts, :duration, 0),
        position: {0.0, 0.0, 0.0, 3.0},
        spline_nodes: Keyword.get(opts, :spline_nodes, [])
      }
    }
  end

  defp with_target(%Mob{unit: unit} = state, target_guid) do
    %{state | unit: %{unit | target: target_guid}}
  end

  defp with_aura(%Mob{unit: unit} = state, %Spell{} = spell) do
    holder = %Holder{spell: spell}
    %{state | unit: %{unit | auras: [holder]}}
  end

  defp hostile_player(distance) do
    guid = player_guid()
    SpatialHash.update(:players, guid, 0, distance, 0.0, 0.0)

    Metadata.put(guid, %{
      alive?: true,
      faction_template: alliance(),
      unit_flags: 0,
      level: 5,
      combat_reach: 1.5,
      attacker_count: 1
    })

    on_exit(fn ->
      SpatialHash.remove(:players, guid)
      Metadata.delete(guid)
    end)

    guid
  end

  defp player_guid do
    Guid.from_low_guid(:player, Unique.integer())
  end

  defp mob_guid do
    Guid.from_low_guid(:mob, 589, Unique.integer())
  end

  defp alliance do
    %FactionTemplate{id: 1, faction: 1, flags: 72, faction_group: 3, friend_group: 2, enemy_group: 12}
  end

  defp defias do
    %FactionTemplate{
      id: 17,
      faction: 15,
      flags: 1,
      faction_group: 8,
      friend_group: 0,
      enemy_group: 1,
      friends_0: 15
    }
  end
end
