defmodule ThistleTea.Game.World.PresenceTest do
  use ExUnit.Case, async: false

  alias ThistleTea.Game.Core.AI.BT.Blackboard
  alias ThistleTea.Game.Core.AI.BT.Context.Perception
  alias ThistleTea.Game.Core.AI.BT.Context.Perception.Request
  alias ThistleTea.Game.Core.Aura
  alias ThistleTea.Game.Core.Combat.PlayerCombat
  alias ThistleTea.Game.Core.Entity.Character
  alias ThistleTea.Game.Core.Entity.Component.Internal
  alias ThistleTea.Game.Core.Entity.Component.MovementBlock
  alias ThistleTea.Game.Core.Entity.Component.Object
  alias ThistleTea.Game.Core.Entity.Component.Player
  alias ThistleTea.Game.Core.Entity.Component.Unit
  alias ThistleTea.Game.Core.Entity.Model
  alias ThistleTea.Game.Core.Entity.TargetRef
  alias ThistleTea.Game.Core.Guid
  alias ThistleTea.Game.Core.Spell
  alias ThistleTea.Game.Core.Spell.Cast
  alias ThistleTea.Game.Core.Spell.Casting
  alias ThistleTea.Game.Core.Spell.CastValidation
  alias ThistleTea.Game.Core.Spell.Effect
  alias ThistleTea.Game.Core.Spell.Target
  alias ThistleTea.Game.Core.WorldRef
  alias ThistleTea.Game.World.Entity.AIEnvironment
  alias ThistleTea.Game.World.Metadata
  alias ThistleTea.Game.World.Position
  alias ThistleTea.Game.World.Position.ClientMotion
  alias ThistleTea.Game.World.Presence
  alias ThistleTea.Game.World.SpatialHash
  alias ThistleTea.Game.World.Spell.SpellTargetInfo
  alias ThistleTea.Game.World.Spell.SpellTargetResolver
  alias ThistleTea.Test.Unique

  describe "enter/2" do
    test "publishes health deficits through entry and subsequent owner updates" do
      character = character(WorldRef.open(0), {1.0, 2.0, 3.0, 1.5}, 12)
      character = %{character | unit: %{character.unit | health: 300, max_health: 1_000}}
      on_exit(fn -> Presence.leave(character) end)
      Presence.enter(character, %{})
      assert Metadata.get(character.object.guid).health_deficit == 700
      Presence.sync(%{character | unit: %{character.unit | health: 1_000}}, %{})
      assert Metadata.get(character.object.guid).health_deficit == 0
    end

    test "publishes metadata and position from one character snapshot" do
      character = character(WorldRef.open(0), {1.0, 2.0, 3.0, 1.5}, 12)
      on_exit(fn -> Presence.leave(character) end)

      assert :ok = Presence.enter(character, %{name: "Alice"})

      assert Metadata.query(character.object.guid, [:name, :area, :orientation, :world]) == %{
               name: "Alice",
               area: 12,
               orientation: 1.5
             }

      assert SpatialHash.get_entity(character.object.guid) ==
               {character.object.guid, WorldRef.open(0), 1.0, 2.0, 3.0}
    end

    test "publishes the active farsight viewpoint" do
      character = character(WorldRef.open(0), {1.0, 2.0, 3.0, 1.5}, 12)
      character = %{character | player: %Player{farsight: 4321}}
      on_exit(fn -> Presence.leave(character) end)

      assert :ok = Presence.enter(character, %{})
      assert Metadata.query(character.object.guid, [:viewpoint]) == %{viewpoint: 4321}
    end

    test "player metadata admits Polymorph through validation and target resolution" do
      caster = character(WorldRef.open(0), {1.0, 2.0, 3.0, 0.0}, 12)
      target = character(WorldRef.open(0), {5.0, 2.0, 3.0, 0.0}, 12)
      on_exit(fn -> Presence.leave(target) end)
      Presence.enter(target, %{alive?: true, friendly?: false, hostile?: true, attackable?: true})

      spell = %Spell{
        id: 118,
        mechanic: 17,
        target_creature_type_mask: 0xC1,
        effects: [%Effect{type: :apply_aura, aura: :mod_confuse, implicit_target_a: :target_enemy}]
      }

      info = Map.put(Metadata.get(target.object.guid), :guid, target.object.guid)
      targets = Target.unit(target.object.guid)

      assert :ok = CastValidation.validate(caster, spell, targets, info, 1_000)
      assert SpellTargetResolver.resolve(caster, spell, targets) == [target.object.guid]

      undead_only = %{spell | target_creature_type_mask: 0x20}
      assert {:error, :bad_targets} = CastValidation.validate(caster, undead_only, targets, info, 1_000)
      assert SpellTargetResolver.resolve(caster, undead_only, targets) == []
    end
  end

  describe "sync/2 spell activity" do
    setup [:spell_observer]

    test "ongoing channels count as casts, while auto-repeat requires an explicit request", %{
      caster: caster,
      observer: observer,
      observe: observe
    } do
      guid = caster.object.guid
      channel = %Cast{phase: :channel_tick, channel_ms: -1, ends_at: nil}
      Presence.enter(%{caster | internal: %{caster.internal | casting: channel}}, %{alive?: true})
      active = observe.(5_000)
      assert Perception.casting?(active, guid)

      shortened = %{channel | channel_ms: 2_000, ends_at: 5_100}
      Presence.sync(%{caster | internal: %{caster.internal | casting: shortened}}, %{})
      assert Perception.casting?(observe.(5_099), guid)
      refute Perception.casting?(observe.(5_100), guid)

      shot = %{target_guid: observer.object.guid}
      Presence.sync(%{caster | internal: %{caster.internal | auto_shot: shot}}, %{})
      repeating = observe.(5_101)
      refute Perception.casting?(repeating, guid)
      assert Perception.casting?(repeating, guid, include_auto_repeat?: true)
    end

    test "observers see active casts through pushback, expiry and cancellation", %{
      caster: caster,
      observer: observer,
      observe: observe
    } do
      guid = caster.object.guid

      spell = %Spell{id: Unique.integer(), cast_time_ms: 2_000}
      cast = Cast.new(spell, Target.unit(observer.object.guid), 1_000)
      caster = %{caster | internal: %{caster.internal | casting: cast}}
      Presence.enter(caster, %{alive?: true})
      assert Perception.casting?(observe.(2_999), guid)
      refute Perception.casting?(observe.(3_000), guid)

      {delayed, _} = Cast.push_back_cast(cast, 2_000)
      caster = %{caster | internal: %{caster.internal | casting: delayed}}
      Presence.sync(caster, %{})
      assert Perception.casting?(observe.(3_000), guid)
      Presence.sync(caster, %{alive?: false})
      refute Perception.casting?(observe.(3_000), guid)
      Presence.sync(Casting.cancel(caster, 3_001), %{alive?: true})
      refute Perception.casting?(observe.(3_001), guid)
    end
  end

  defp spell_observer(_context) do
    world = WorldRef.instance(999, Unique.integer())
    caster = character(world, {5.0, 2.0, 3.0, 0.0}, 12)
    observer = character(world, {1.0, 2.0, 3.0, 0.0}, 12)
    on_exit(fn -> Presence.leave(caster) end)
    observe = fn now -> AIEnvironment.context(observer, now, Request.actor(caster.object.guid)).perception end
    {:ok, caster: caster, observer: observer, observe: observe}
  end

  describe "sync/2" do
    test "spell admission follows carrier publication and removal" do
      character = character(WorldRef.open(0), {1.0, 2.0, 3.0, 0.0}, 12)
      caster = character(WorldRef.open(0), {1.0, 2.0, 3.0, 0.0}, 12)

      flag = %Spell{
        id: 23_333,
        aura_interrupt_flags: 0x00200000,
        effects: [%Effect{index: 0, type: :apply_aura, aura: :dummy}]
      }

      {carrying, _} = Aura.apply_spell(character, character.object.guid, 60, flag, 0)
      on_exit(fn -> Presence.leave(character) end)
      Presence.enter(carrying, %{})

      protection = %Spell{
        id: 1022,
        effects: [
          %Effect{index: 0, type: :apply_aura, aura: :school_immunity, misc_value: 1, implicit_target_a: :target_ally}
        ]
      }

      info = SpellTargetInfo.build(carrying, carrying.object.guid, protection)
      assert info.invulnerability_interruptible?

      assert CastValidation.validate(caster, protection, Target.unit(carrying.object.guid), info, 100) ==
               {:error, :target_aurastate}

      {released, _} = Aura.remove_spells(carrying, [23_333], 100)
      Presence.sync(released, %{})
      refute SpellTargetInfo.build(released, released.object.guid, protection).invulnerability_interruptible?
    end

    test "spell snapshots follow current translation speed and clear it when movement stops" do
      character = character(WorldRef.open(0), {1.0, 2.0, 3.0, 0.0}, 12)
      character = %{character | movement_block: %{character.movement_block | movement_flags: 1, run_speed: 7.0}}
      on_exit(fn -> Presence.leave(character) end)
      Presence.enter(character, %{})
      assert SpellTargetInfo.build(character, character.object.guid, %Spell{}).lateral_speed == 7.0

      slowed = %{character | movement_block: %{character.movement_block | run_speed: 3.5}}
      Presence.sync(slowed, %{})
      assert SpellTargetInfo.build(character, character.object.guid, %Spell{}).lateral_speed == 3.5

      Presence.relocate(%{slowed | movement_block: %{slowed.movement_block | movement_flags: 0}})
      assert SpellTargetInfo.build(character, character.object.guid, %Spell{}).lateral_speed == 0.0
    end

    test "publishes actual attack targets separately from UI selection and releases combat references" do
      character = character(WorldRef.open(0), {1.0, 2.0, 3.0, 0.0}, 12)
      character = %{character | unit: %{character.unit | target: 42}}
      character = PlayerCombat.gain_threat_ref(character, 50, 1, 0)
      on_exit(fn -> Presence.leave(character) end)
      Presence.enter(character, %{})
      assert Metadata.get(character.object.guid).combat_victim_guid == nil
      assert Metadata.get(character.object.guid).combat_targets == [50]

      blackboard = %Blackboard{}

      blackboard = %{
        blackboard
        | combat: %{blackboard.combat | auto_attacking: true, auto_attack_target: %TargetRef{guid: 77}}
      }

      character = %{character | internal: %{character.internal | blackboard: blackboard}}
      Presence.sync(character, %{})
      assert Metadata.get(character.object.guid).combat_victim_guid == 77

      character = PlayerCombat.lose_threat_ref(character, 50, 1)

      character = %{
        character
        | internal: %{character.internal | blackboard: %Blackboard{}, auto_shot: %{target_guid: 88}}
      }

      Presence.sync(character, %{})
      assert Metadata.get(character.object.guid).combat_victim_guid == 88
      assert Metadata.get(character.object.guid).combat_targets == []

      character = %{character | internal: %{character.internal | in_combat: false}}
      Presence.sync(character, %{})
      assert Metadata.get(character.object.guid).combat_victim_guid == nil
    end

    test "publishes transformed reach and restores native geometry" do
      character = character(WorldRef.open(0), {1.0, 2.0, 3.0, 0.0}, 12)

      character = %{
        character
        | unit: %Unit{
            health: 100,
            max_health: 100,
            level: 60,
            auras: [],
            display_id: 49,
            native_display_id: 49,
            bounding_radius: 0.389,
            combat_reach: 1.5,
            base_bounding_radius: 0.389,
            base_combat_reach: 1.5
          }
      }

      on_exit(fn -> Presence.leave(character) end)
      Presence.enter(character, %{})

      spell = %Spell{
        id: 900_070,
        duration_ms: 1_000,
        effects: [
          %Effect{
            index: 0,
            type: :apply_aura,
            aura: :transform,
            appearance: %Model{display_id: 100, scale: 2.0, bounding_radius: 0.6, combat_reach: 2.5}
          }
        ]
      }

      {transformed, _events} = Aura.apply_spell(character, character.object.guid, 60, spell, 1_000)
      Presence.sync(transformed, %{combat_reach: 1.5})

      assert Metadata.query(character.object.guid, [:display_id, :scale_x, :bounding_radius, :combat_reach]) ==
               %{display_id: 100, scale_x: 2.0, bounding_radius: 1.2, combat_reach: 5.0}

      {restored, _events} = Aura.expire_due(transformed, 2_000)
      Presence.sync(restored, %{})
      assert Metadata.query(character.object.guid, [:display_id, :combat_reach]) == %{display_id: 49, combat_reach: 1.5}
    end

    test "publishes and clears form restrictions from the owner's current state" do
      character = character(WorldRef.open(0), {1.0, 2.0, 3.0, 0.0}, 12)
      on_exit(fn -> Presence.leave(character) end)
      Presence.enter(character, %{})
      assert Metadata.get(character.object.guid).shapeshift_form == 0
      shifted = %{character | unit: %{character.unit | shapeshift_form: 1}}
      Presence.sync(shifted, %{shapeshift_form: 0})
      assert Metadata.get(character.object.guid).shapeshift_form == 1
      Presence.sync(character, %{})
      assert Metadata.get(character.object.guid).shapeshift_form == 0
    end

    test "derives creature type from the current form and restores humanoid on removal" do
      character = character(WorldRef.open(0), {1.0, 2.0, 3.0, 0.0}, 12)
      on_exit(fn -> Presence.leave(character) end)
      Presence.enter(character, %{})
      assert Metadata.query(character.object.guid, [:creature_type]) == %{creature_type: 7}

      for form <- [1, 3, 4, 5, 8, 14, 15, 16] do
        shifted = %{character | unit: %{character.unit | shapeshift_form: form}}
        Presence.sync(shifted, %{creature_type: 7})
        assert Metadata.query(character.object.guid, [:creature_type]) == %{creature_type: 1}
      end

      for form <- [0, 2, 17, 18, 19, 28, 30, 31, 32] do
        shifted = %{character | unit: %{character.unit | shapeshift_form: form}}
        Presence.sync(shifted, %{})
        assert Metadata.query(character.object.guid, [:creature_type]) == %{creature_type: 7}
      end
    end
  end

  describe "relocate/2" do
    test "moves spatial and metadata location together while preserving other metadata" do
      character = character(WorldRef.open(0), {1.0, 2.0, 3.0, 1.5}, 12)
      on_exit(fn -> Presence.leave(character) end)
      Presence.enter(character, %{name: "Alice"})

      relocated = character(WorldRef.instance(389, 7), {4.0, 5.0, 6.0, 2.5}, 43, character.object.guid)

      assert :ok = Presence.relocate(relocated, %{moving_until: 900})

      assert Metadata.query(character.object.guid, [:name, :area, :orientation, :moving_until]) == %{
               name: "Alice",
               area: 43,
               orientation: 2.5,
               moving_until: 900
             }

      assert SpatialHash.get_entity(character.object.guid) ==
               {character.object.guid, WorldRef.instance(389, 7), 4.0, 5.0, 6.0}
    end
  end

  describe "relocate_client/5" do
    test "publishes metadata, stationary origin, and bounded motion together" do
      character = character(WorldRef.open(0), {1.0, 2.0, 3.0, 0.0}, 12)
      on_exit(fn -> Presence.leave(character) end)

      assert :ok = Presence.relocate_client(character, %{moving_until: 1_750}, {70.0, 0.0, 0.0}, 1_000, 750)

      assert %ClientMotion{origin: origin, velocity: velocity} = Position.projection(character.object.guid)
      assert origin == {1.0, 2.0, 3.0}
      assert velocity == {70.0, 0.0, 0.0}

      assert Position.get(character.object.guid, 1_100) == {WorldRef.open(0), 8.0, 2.0, 3.0}
    end
  end

  describe "leave/1" do
    test "withdraws metadata and spatial position together" do
      character = character(WorldRef.open(0), {1.0, 2.0, 3.0, 1.5}, 12)
      Presence.enter(character, %{name: "Alice"})

      assert :ok = Presence.leave(character)
      assert Metadata.get(character.object.guid) == nil
      assert SpatialHash.get_entity(character.object.guid) == nil
    end
  end

  defp character(world, position, area, guid \\ nil) do
    %Character{
      object: %Object{guid: guid || Guid.from_low_guid(:player, Unique.integer())},
      unit: %Unit{health: 100, max_health: 100, auras: []},
      internal: %Internal{world: world, area: area},
      movement_block: %MovementBlock{position: position}
    }
  end
end
