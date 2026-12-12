defmodule ThistleTea.Game.World.Loader.QuestVmangosTest do
  use ExUnit.Case, async: false

  alias ThistleTea.Game.Core.AI.ScriptStep
  alias ThistleTea.Game.Core.Condition
  alias ThistleTea.Game.Core.Condition.Context
  alias ThistleTea.Game.Core.Condition.InstanceDataSnapshot, as: Snapshot
  alias ThistleTea.Game.Core.Condition.Subject
  alias ThistleTea.Game.Core.Entity.Character
  alias ThistleTea.Game.Core.Entity.Component.Player
  alias ThistleTea.Game.Core.Entity.ItemTemplate
  alias ThistleTea.Game.Core.Guid
  alias ThistleTea.Game.Core.Quest
  alias ThistleTea.Game.Core.Quest.QuestDependencies.Prerequisite
  alias ThistleTea.Game.Core.Quest.QuestLog
  alias ThistleTea.Game.Core.WorldRef
  alias ThistleTea.Game.World.Entity.Player.Quests
  alias ThistleTea.Game.World.Loader.Loot, as: LootLoader
  alias ThistleTea.Game.World.Loader.Quest, as: QuestLoader

  @moduletag :vmangos_db

  setup do
    QuestLoader.init()
    QuestLoader.load_all()
    :ok
  end

  describe "load_all/0" do
    test "Ferocitas drops the necklace containing Tallonkai's Jewel" do
      {:ok, log} = QuestLog.add(%{}, 2459)
      character = %Character{player: %Player{quest_log: log}}
      needed = Quests.needed_items(character)

      loot = LootLoader.generate(7234, 0, 0, &MapSet.member?(needed, &1))
      assert Enum.any?(loot.items, &(&1.item_id == 8049 and &1.quest_item))
      assert MapSet.member?(needed, 8050)
      assert Quests.quest_item_counts(character) == %{8050 => 0}
    end

    test "preloads patch-appropriate world event links" do
      for {id, event} <- [{172, 10}, {1_468, 10}, {8_311, 12}, {8_980, 8}] do
        assert %Quest{event_id: ^event} = QuestLoader.get(id)
      end

      assert %Quest{event_id: 0} = QuestLoader.get(54)
      assert %Quest{event_id: 0} = QuestLoader.get(8_795)
      assert Enum.count(:ets.tab2list(QuestLoader), &match?({{:quest, _}, %Quest{event_id: id}} when id > 0, &1)) == 63
    end

    test "compiles real chapter prerequisites, exclusive choices, breadcrumbs, and skills" do
      for id <- 339..342 do
        assert QuestLoader.get(id).dependencies.prerequisites == [
                 %Prerequisite{quest_id: 338, state: :current, group_quests: [338]}
               ]
      end

      assert QuestLoader.get(1282).dependencies.exclusive_quests == [{1302, false}]
      assert QuestLoader.get(1302).dependencies.exclusive_quests == [{1282, false}]
      assert Enum.map(QuestLoader.get(690).dependencies.breadcrumb_targets, & &1.id) == [691]
      assert {690, false} in QuestLoader.get(691).dependencies.dependent_breadcrumb_quests
      assert %Quest{required_skill: 185, required_skill_value: 50} = QuestLoader.get(90)
    end

    test "preloads game-object relations independently of creatures with the same entry" do
      assert QuestLoader.given_by(:game_object, 35) == [138]
      assert QuestLoader.ended_by(:game_object, 35) == [136]
      assert QuestLoader.given_by(:game_object, 68) == [176]
      refute 176 in QuestLoader.given_by(:unit, 68)
      assert QuestLoader.given_by(:item, 68) == []
      assert QuestLoader.ended_by(:player, 35) == []
    end

    test "preloads original quest-starting items for abandonment exchanges" do
      assert %Quest{src_item_id: 2223, start_item_template: %ItemTemplate{entry: 1307, start_quest: 123}} =
               QuestLoader.get(123)

      assert %Quest{src_item_id: 2794, start_item_template: %ItemTemplate{entry: 2794}} = QuestLoader.get(337)
      assert %Quest{src_item_id: 21_921, start_item_template: nil} = QuestLoader.get(8897)
    end

    test "preloads every required condition tree" do
      conditioned_quests =
        QuestLoader
        |> :ets.tab2list()
        |> Enum.flat_map(fn
          {{:quest, _quest_id}, %Quest{required_condition_id: condition_id} = quest} when condition_id > 0 -> [quest]
          _entry -> []
        end)

      assert length(conditioned_quests) == 76

      Enum.each(conditioned_quests, fn quest ->
        assert %Condition{entry: entry} = quest.required_condition
        assert entry == quest.required_condition_id

        refute Enum.any?(flatten(quest.required_condition), fn condition ->
                 condition.type == {:unsupported, :unresolved}
               end)
      end)
    end

    test "resolves pinned bank, quest availability, and instance data roots" do
      assert %Quest{required_condition: taste_of_flame} = QuestLoader.get(4_022)
      assert Enum.any?(flatten(taste_of_flame), &(&1.type == :item_with_bank and &1.value1 == 10_575))

      assert %Quest{required_condition: zameks_distraction} = QuestLoader.get(1_191)
      assert Enum.any?(flatten(zameks_distraction), &(&1.type == :quest_available and &1.value1 == 1_194))
      assert %Quest{required_condition_id: 0, required_condition: nil} = QuestLoader.get(1_194)

      assert %Quest{required_condition: %Condition{entry: 3_755, type: :instance_data}} = QuestLoader.get(5_122)
      assert %Quest{required_condition: %Condition{entry: 3_757, type: :instance_data}} = QuestLoader.get(5_125)
    end

    test "quest roots need no source facts or target swapping" do
      nodes = conditioned_quests() |> Enum.flat_map(&flatten(&1.required_condition))

      refute Enum.any?(nodes, & &1.swap_targets?)

      source_only_types = [
        :source_entry,
        :db_guid,
        :cannot_path_to_victim,
        :has_flag,
        :last_waypoint,
        :creature_group_member,
        :creature_group_dead
      ]

      refute Enum.any?(nodes, &(&1.type in source_only_types))
    end

    test "74 roots are evaluable without a snapshot and all roots evaluate with registered instance data" do
      target = %Subject{
        guid: 1,
        kind: :player,
        level: 60,
        race: 1,
        class: 1,
        zone_id: 0,
        area_id: 0,
        aura_ids: MapSet.new(),
        aura_effects: MapSet.new(),
        skills: %{},
        quest_log: %{},
        rewarded_quests: MapSet.new(),
        reputation: %{},
        item_counts_with_bank: %{}
      }

      context =
        Context.new(
          source: nil,
          target: target,
          quests: %{1_194 => QuestLoader.get(1_194)},
          environment: %{condition_results: map_event_results()}
        )

      {known, unknown} =
        Enum.split_with(conditioned_quests(), fn quest ->
          Condition.evaluate(context, quest.required_condition) in [:met, :unmet]
        end)

      assert length(known) == 74
      assert Enum.map(unknown, & &1.id) |> Enum.sort() == [5_122, 5_125]

      Enum.each(unknown, fn quest ->
        assert {:unknown, reasons} = Condition.evaluate(context, quest.required_condition)
        assert Enum.all?(reasons, &(&1.capability == {:missing_fact, :world, :instance_data}))
      end)

      world = WorldRef.instance(329, 1)

      zero = %Snapshot{
        world: world,
        status: :available,
        script_name: "instance_stratholme",
        fields: %{7 => {:ok, 0}}
      }

      two = %{zero | fields: %{7 => {:ok, 2}}}
      zero_context = %{context | world: %{instance_data: zero}}
      two_context = %{context | world: %{instance_data: two}}

      assert Condition.evaluate(zero_context, QuestLoader.get(5_122).required_condition) == :met
      assert Condition.evaluate(zero_context, QuestLoader.get(5_125).required_condition) == :unmet
      assert Condition.evaluate(two_context, QuestLoader.get(5_122).required_condition) == :unmet
      assert Condition.evaluate(two_context, QuestLoader.get(5_125).required_condition) == :met
    end

    test "preloads quest start scripts" do
      assert %Quest{
               start_script_id: 54,
               start_script_steps: [
                 %ScriptStep{command: :cast_spell, datalong: 6245},
                 %ScriptStep{command: :emote, datalong: 113},
                 %ScriptStep{command: :talk}
               ]
             } = QuestLoader.get(54)
    end

    test "preloads quest complete scripts" do
      assert %Quest{
               complete_script_id: 67,
               complete_script_steps: [
                 %ScriptStep{command: :summon_creature, datalong: 2044},
                 %ScriptStep{command: :attack_start}
               ]
             } = QuestLoader.get(67)
    end

    test "resolves escort event conditions and outcome scripts" do
      assert %Quest{start_script_steps: steps} = QuestLoader.get(648)
      event = Enum.find(steps, &(&1.command == :start_map_event))

      assert event.failure_condition.type == :escort
      assert event.failure_condition.value2 == 80
      assert [%ScriptStep{command: :fail_quest, datalong: 648} | _steps] = event.sub_scripts[64_801]
      assert [%ScriptStep{} | _steps] = event.sub_scripts[64_802]
    end

    test "resolves game object database guid targets" do
      assert %Quest{complete_script_steps: steps} = QuestLoader.get(848)
      step = Enum.find(steps, &(&1.command == :activate_object))

      assert step.target_type == :game_object_with_guid
      assert Guid.entity_type(step.buddy_guid) == :game_object
      assert Guid.low_guid(step.buddy_guid) == 13_292
    end

    test "preloads scripted game object spawns" do
      assert %Quest{complete_script_steps: steps} = QuestLoader.get(308)
      step = Enum.find(steps, &(&1.command == :respawn_game_object))

      assert step.datalong == 35_875
      assert step.game_object_spawn.object.entry == 270
      assert Guid.low_guid(step.game_object_spawn.object.guid) == 35_875
    end

    test "resolves script termination conditions" do
      assert %Quest{start_script_steps: steps} = QuestLoader.get(5_713)
      step = Enum.find(steps, &(&1.command == :terminate_condition))

      assert step.termination_condition.entry == 5_713
      assert step.termination_condition.type == :map_event_active
    end

    test "preloads scripted equipment item templates" do
      assert %Quest{complete_script_steps: steps} = QuestLoader.get(112)
      step = Enum.find(steps, &(&1.command == :set_equipment and &1.delay_ms == 0))

      assert [
               %ItemTemplate{entry: 3_699},
               %ItemTemplate{entry: 3_697},
               :unchanged
             ] = step.equipment_items
    end

    test "preloads scripted door spawns" do
      assert %Quest{start_script_steps: steps} = QuestLoader.get(6_482)
      step = Enum.find(steps, &(&1.command == :open_door))

      assert step.datalong == 48_166
      assert Guid.low_guid(step.game_object_spawn.object.guid) == 48_166
    end
  end

  defp flatten(%Condition{children: children} = condition) do
    [condition | Enum.flat_map(children, &flatten/1)]
  end

  defp conditioned_quests do
    QuestLoader
    |> :ets.tab2list()
    |> Enum.flat_map(fn
      {{:quest, _quest_id}, %Quest{required_condition_id: condition_id} = quest} when condition_id > 0 -> [quest]
      _entry -> []
    end)
  end

  defp map_event_results do
    conditioned_quests()
    |> Enum.flat_map(&flatten(&1.required_condition))
    |> Enum.filter(&(&1.type == :map_event_active))
    |> Map.new(&{&1.entry, :unmet})
  end
end
