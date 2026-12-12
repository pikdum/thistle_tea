defmodule ThistleTea.Game.Core.AI.BT.Context.Perception do
  @moduledoc """
  Immutable world observations captured for one behavior-tree tick.
  """

  alias __MODULE__.Observation
  alias ThistleTea.Game.Core.Guid

  @enforce_keys [:now, :origin, :entities, :nearby]
  defstruct [:now, :origin, :entities, :nearby]

  def empty(now \\ 0), do: new(now, nil, %{}, %{mobs: [], players: [], game_objects: []})

  def new(now, origin, entities, nearby) when is_integer(now) and is_map(entities) and is_map(nearby) do
    %__MODULE__{now: now, origin: origin, entities: entities, nearby: nearby}
  end

  def position(%__MODULE__{} = perception, guid) do
    case observation(perception, guid) do
      %Observation{position: position} -> position
      nil -> nil
    end
  end

  def grounded_position(%__MODULE__{} = perception, guid) do
    case observation(perception, guid) do
      %Observation{grounded_position: position} -> position
      nil -> nil
    end
  end

  def swimmable?(%__MODULE__{} = perception, guid) do
    case observation(perception, guid) do
      %Observation{swimmable?: swimmable?} -> swimmable?
      nil -> nil
    end
  end

  def projected_position(%__MODULE__{} = perception, guid, horizon_ms)
      when is_integer(horizon_ms) and horizon_ms >= 0 do
    case observation(perception, guid) do
      %Observation{} = observation -> project(observation, horizon_ms, perception.now)
      nil -> nil
    end
  end

  def distance(%__MODULE__{} = perception, guid) do
    case observation(perception, guid) do
      %Observation{distance: distance} -> distance
      nil -> nil
    end
  end

  def casting?(%__MODULE__{now: now} = perception, guid, opts \\ []) do
    case metadata(perception, guid) do
      %{alive?: false} -> false
      %{spell_activity: {:casting, nil}} -> true
      %{spell_activity: {:casting, deadline}} when is_integer(deadline) -> now < deadline
      %{spell_activity: :auto_repeat} -> Keyword.get(opts, :include_auto_repeat?, false)
      _ -> false
    end
  end

  def moving?(%__MODULE__{} = perception, guid) do
    case observation(perception, guid) do
      %Observation{moving?: moving?} -> moving?
      nil -> false
    end
  end

  def metadata(%__MODULE__{} = perception, guid) do
    case observation(perception, guid) do
      %Observation{metadata: metadata} -> metadata
      nil -> nil
    end
  end

  def range_target(%__MODULE__{} = perception, guid) do
    Map.merge(metadata(perception, guid) || %{}, %{guid: guid, position: position(perception, guid)})
  end

  def aggro_level(%__MODULE__{} = perception, guid) do
    case observation(perception, guid) do
      %Observation{controller_level: level} when is_integer(level) -> level
      %Observation{metadata: %{level: level}} when is_integer(level) -> level
      _ -> 1
    end
  end

  def entry(%__MODULE__{} = perception, guid) do
    case metadata(perception, guid) do
      %{entry: entry} when is_integer(entry) -> entry
      _ -> Guid.entry(guid)
    end
  end

  def actor(%__MODULE__{} = perception, guid) when is_integer(guid) do
    case observation(perception, guid) do
      %Observation{metadata: metadata, owner: owner} when is_map(metadata) ->
        metadata |> Map.put(:guid, guid) |> put_owner(owner)

      _missing ->
        %{guid: guid}
    end
  end

  def nearby(%__MODULE__{nearby: nearby}, kind, radius)
      when kind in [:mobs, :players, :game_objects] and is_number(radius) do
    nearby
    |> Map.get(kind, [])
    |> Enum.filter(fn {_guid, distance} -> is_number(distance) and distance <= radius end)
  end

  def nearby(%__MODULE__{}, _kind, _radius), do: []

  def line_of_sight?(%__MODULE__{} = perception, guid) do
    case observation(perception, guid) do
      %Observation{line_of_sight?: visible?} -> visible?
      nil -> true
    end
  end

  defp observation(%__MODULE__{entities: entities}, guid), do: Map.get(entities, guid)

  defp put_owner(actor, owner) when is_map(owner), do: Map.put(actor, :owner, owner)
  defp put_owner(actor, _owner), do: actor

  defp project(
         %Observation{
           grounded_position: {world, x, y, z},
           metadata: %{movement_velocity: {vx, vy, vz}, moving_until: moving_until}
         },
         horizon_ms,
         now
       )
       when is_number(vx) and is_number(vy) and is_number(vz) and is_integer(moving_until) and moving_until > now do
    seconds = horizon_ms / 1_000
    {world, x + vx * seconds, y + vy * seconds, z + vz * seconds}
  end

  defp project(%Observation{grounded_position: position}, _horizon_ms, _now) when is_tuple(position), do: position
  defp project(%Observation{position: position}, _horizon_ms, _now), do: position
end
