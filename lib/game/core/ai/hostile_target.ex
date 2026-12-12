defmodule ThistleTea.Game.Core.AI.HostileTarget do
  @moduledoc """
  Selects an attacker for scripted actions and creature spell lists.
  The threat offset applies before eligibility checks. A selector that
  excludes the tank never skips a second attacker when the tank is out of range.
  """
  import Bitwise, only: [&&&: 2]

  alias ThistleTea.Game.Core.AI.BT.Combat
  alias ThistleTea.Game.Core.AI.BT.Context
  alias ThistleTea.Game.Core.AI.BT.Context.Perception
  alias ThistleTea.Game.Core.AI.BT.Context.Random
  alias ThistleTea.Game.Core.Combat.Threat
  alias ThistleTea.Game.Core.Guid
  alias ThistleTea.Game.Core.Spell
  alias ThistleTea.Game.Core.Spell.Range, as: SpellRange

  @line_of_sight 0x001
  @player 0x002
  @mana 0x004
  @melee 0x040
  @ranged 0x080
  @no_totem 0x100
  @player_not_gm 0x200
  @non_mana 0x1000

  defguard selector?(kind)
           when kind in [
                  :hostile_second_aggro,
                  :hostile_last_aggro,
                  :hostile_random,
                  :hostile_random_not_top,
                  :hostile_nearest,
                  :hostile_farthest
                ]

  def select(state, kind, flags, spell, %Context{} = context) when selector?(kind) do
    offset = if kind in [:hostile_second_aggro, :hostile_random_not_top], do: 1, else: 0

    candidates =
      for {guid, _threat} <- Enum.drop(Threat.entries(state), offset),
          flags_allow?(state, guid, flags, context),
          spell_allows?(state, spell, guid, context.perception),
          do: guid

    choose(kind, candidates, state, context)
  end

  def flags_allow?(state, guid, flags, %Context{perception: perception} = context) do
    flags = if flags == 0, do: @no_totem, else: flags
    metadata = Perception.metadata(perception, guid) || %{}

    ((flags &&& @line_of_sight) == 0 or Perception.line_of_sight?(perception, guid)) and
      ((flags &&& @player + @player_not_gm) == 0 or Guid.entity_type(guid) == :player) and
      unit_allows?(flags, metadata) and
      melee_allows?(flags, state, guid, context)
  end

  defp unit_allows?(flags, metadata) do
    power = metadata[:power_type]

    ((flags &&& @no_totem) == 0 or metadata[:totem?] != true) and
      ((flags &&& @mana) == 0 or power == 0) and
      ((flags &&& @non_mana) == 0 or (is_integer(power) and power != 0))
  end

  defp melee_allows?(flags, state, guid, context) do
    case flags &&& @melee + @ranged do
      0 -> true
      @melee -> Combat.in_melee_range?(state, guid, context)
      @ranged -> not Combat.in_melee_range?(state, guid, context)
      _both -> false
    end
  end

  defp spell_allows?(state, %Spell{} = spell, guid, perception) do
    target = Perception.range_target(perception, guid)
    Map.get(target, :alive?) != false and SpellRange.selection_in_range?(state, spell, target)
  end

  defp spell_allows?(_state, nil, _guid, _perception), do: true

  defp choose(_kind, [], _state, _context), do: nil
  defp choose(:hostile_second_aggro, [second | _rest], _state, _context), do: second
  defp choose(:hostile_last_aggro, candidates, _state, _context), do: List.last(candidates)

  defp choose(kind, candidates, _state, %Context{random: random})
       when kind in [:hostile_random, :hostile_random_not_top], do: Random.choice(random, candidates)

  defp choose(kind, candidates, state, %Context{perception: perception}) do
    distances =
      for guid <- candidates,
          distance = distance(kind, state, guid, perception),
          is_number(distance),
          do: {guid, distance}

    order = if kind == :hostile_nearest, do: &<=/2, else: &>=/2
    distances |> Enum.min_by(&elem(&1, 1), order, fn -> {nil, 0} end) |> elem(0)
  end

  defp distance(:hostile_nearest, _state, guid, perception), do: Perception.distance(perception, guid)

  defp distance(:hostile_farthest, state, guid, perception) do
    case SpellRange.combat_distance(state, Perception.range_target(perception, guid)) do
      {:ok, distance} -> distance
      _missing -> Perception.distance(perception, guid)
    end
  end
end
