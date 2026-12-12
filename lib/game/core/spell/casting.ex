defmodule ThistleTea.Game.Core.Spell.Casting do
  @moduledoc """
  Entity transitions for the spell-cast state machine.

  The behavior tree schedules these transitions; this module owns preparation,
  launch, impact, channel ticks, and finish.
  """
  alias ThistleTea.Game.Core.AI.BT.Context.Perception
  alias ThistleTea.Game.Core.Aura, as: AuraCore
  alias ThistleTea.Game.Core.Aura.Heartbeat
  alias ThistleTea.Game.Core.Aura.Holder
  alias ThistleTea.Game.Core.Battleground.AlteracValley.Beacon
  alias ThistleTea.Game.Core.Battleground.Insignia
  alias ThistleTea.Game.Core.Class.Hunter
  alias ThistleTea.Game.Core.Class.Paladin
  alias ThistleTea.Game.Core.Combat.Disarm
  alias ThistleTea.Game.Core.Combat.FeignDeath
  alias ThistleTea.Game.Core.Combat.Hostility
  alias ThistleTea.Game.Core.Combat.Reactive
  alias ThistleTea.Game.Core.Combat.WeaponDamage
  alias ThistleTea.Game.Core.Effects
  alias ThistleTea.Game.Core.Entity
  alias ThistleTea.Game.Core.Entity.Character
  alias ThistleTea.Game.Core.Entity.Component.Internal
  alias ThistleTea.Game.Core.Guid
  alias ThistleTea.Game.Core.Item.Ammunition
  alias ThistleTea.Game.Core.Item.Enchantments
  alias ThistleTea.Game.Core.Item.ItemUse
  alias ThistleTea.Game.Core.Loot.Pickpocket
  alias ThistleTea.Game.Core.Movement.Charge
  alias ThistleTea.Game.Core.Pet.Companion
  alias ThistleTea.Game.Core.Pet.PetLearning
  alias ThistleTea.Game.Core.Power.Resources
  alias ThistleTea.Game.Core.Profession.OpenLock
  alias ThistleTea.Game.Core.Spell
  alias ThistleTea.Game.Core.Spell.AutoRepeat
  alias ThistleTea.Game.Core.Spell.Cast
  alias ThistleTea.Game.Core.Spell.CastContext
  alias ThistleTea.Game.Core.Spell.CasterState
  alias ThistleTea.Game.Core.Spell.CastingCombat
  alias ThistleTea.Game.Core.Spell.CastMovement
  alias ThistleTea.Game.Core.Spell.CastResolution
  alias ThistleTea.Game.Core.Spell.CastResolution.Costs
  alias ThistleTea.Game.Core.Spell.CastResolution.Followups
  alias ThistleTea.Game.Core.Spell.CastResolution.Impact
  alias ThistleTea.Game.Core.Spell.CastResolution.PowerCost
  alias ThistleTea.Game.Core.Spell.CastValidation
  alias ThistleTea.Game.Core.Spell.Chain
  alias ThistleTea.Game.Core.Spell.Cooldowns
  alias ThistleTea.Game.Core.Spell.LocationTargets
  alias ThistleTea.Game.Core.Spell.MeleeSpell
  alias ThistleTea.Game.Core.Spell.Modifiers
  alias ThistleTea.Game.Core.Spell.Mount
  alias ThistleTea.Game.Core.Spell.ObjectTargets
  alias ThistleTea.Game.Core.Spell.Posture
  alias ThistleTea.Game.Core.Spell.Proc
  alias ThistleTea.Game.Core.Spell.ProcOrigin
  alias ThistleTea.Game.Core.Spell.Radius
  alias ThistleTea.Game.Core.Spell.Requirements
  alias ThistleTea.Game.Core.Spell.Scripts
  alias ThistleTea.Game.Core.Spell.Semantics
  alias ThistleTea.Game.Core.Spell.SendEvent
  alias ThistleTea.Game.Core.Spell.SharedDamage
  alias ThistleTea.Game.Core.Spell.SpellEffect
  alias ThistleTea.Game.Core.Spell.SpellMagnet
  alias ThistleTea.Game.Core.Spell.SpellResist
  alias ThistleTea.Game.Core.Spell.Stealth
  alias ThistleTea.Game.Core.Spell.Target
  alias ThistleTea.Game.Core.Spell.TargetResolver
  alias ThistleTea.Game.Core.Spell.UnitTargets
  alias ThistleTea.Game.Core.Stats.CastSpeed

  def activity(%{internal: %Internal{casting: %Cast{phase: :preparing} = cast}}), do: {:casting, Cast.launch_at(cast)}

  def activity(%{internal: %Internal{casting: %Cast{phase: :channel_tick, ends_at: ends_at}}}), do: {:casting, ends_at}

  def activity(%{internal: %Internal{auto_shot: %{}}}), do: :auto_repeat
  def activity(_entity), do: nil

  def start(entity, spell, targets, now, cast_item_guid \\ nil, cast_item_id \\ 0, opts \\ [])

  def start(
        %{internal: %Internal{}} = character,
        %Spell{} = spell,
        %Target{} = targets,
        now,
        cast_item_guid,
        cast_item_id,
        opts
      )
      when is_integer(now) do
    with :ok <- Disarm.validate(character, spell),
         :ok <- Stealth.validate(character, spell) do
      start_available_spell(character, spell, targets, now, cast_item_guid, cast_item_id, opts)
    else
      {:error, reason} ->
        requested = Keyword.get(opts, :requested_spell) || spell
        Effects.enqueue(character, Effects.spell_cast_failed(requested, reason))
    end
  end

  def start(entity, _spell, _targets, _now, _cast_item_guid, _cast_item_id, _opts), do: entity

  def start_triggered(entity, %Spell{} = spell, %Target{} = targets, now, cast_item_guid, context \\ nil) do
    modifiers = if context, do: context.spell_modifiers, else: Modifiers.snapshot(entity, spell)

    casting = %{
      Cast.new(%{spell | cast_time_ms: 0}, targets, now, modifiers)
      | triggered?: true,
        trigger_context: context,
        cast_item_guid: cast_item_guid
    }

    casting = CastMovement.anchor(casting, entity)
    entity |> cancel(now) |> put_cast(casting) |> complete(now)
  end

  defp start_available_spell(character, spell, targets, now, cast_item_guid, cast_item_id, opts) do
    preserve_stealth? = Stealth.preserve?(character, spell, Keyword.get(opts, :stealth_roll))
    opts = Keyword.put(opts, :preserve_stealth?, preserve_stealth?)

    character =
      character
      |> Mount.prepare_cast(spell, now)
      |> interrupt_action_auras(:action, spell, now, preserve_stealth?)

    character = AutoRepeat.interrupt(character, now)
    spell = WeaponDamage.prepare_spell(character, spell)

    cond do
      Spell.auto_repeat?(spell) and match?(%Character{}, character) ->
        AutoRepeat.start(character, spell, targets, now)

      Spell.attribute?(spell, :on_next_swing) ->
        MeleeSpell.queue_next_swing(character, spell)

      true ->
        do_start(character, spell, targets, now, cast_item_guid, cast_item_id, opts)
    end
  end

  defp do_start(
         %{internal: %Internal{} = internal} = character,
         %Spell{} = spell,
         %Target{} = targets,
         now,
         cast_item_guid,
         cast_item_id,
         opts
       ) do
    modifier_holder_ids = Modifiers.consumable_holder_ids(character, spell)
    spell = %{spell | cast_time_ms: Modifiers.integer_value(character, spell, :casting_time, spell.cast_time_ms || 0)}

    casting =
      spell
      |> Cast.new(targets, now, Modifiers.snapshot(character, spell))
      |> Cast.apply_speed_multiplier(CastSpeed.multiplier(character.unit, spell))
      |> CastMovement.anchor(character)
      |> then(
        &%{
          &1
          | cast_item_guid: cast_item_guid,
            cast_item_id: cast_item_id,
            modifier_holder_ids: modifier_holder_ids,
            preserve_stealth?: Keyword.fetch!(opts, :preserve_stealth?),
            requested_spell: Keyword.get(opts, :requested_spell)
        }
      )

    character = %{character | internal: %{internal | casting: casting}}
    character = Cooldowns.trigger_gcd(character, spell, now)

    if casting.cast_time_ms == 0 and Cast.channeled?(casting) do
      case advance(character, now) do
        {:waiting, character, _delay_ms} -> character
        {:finished, character} -> character
      end
    else
      character
    end
  end

  def advance(entity, now, perception \\ nil)

  def advance(%{internal: %Internal{casting: %Cast{}}} = entity, now, perception) when is_integer(now) do
    entity = interrupt_movement(entity, now)

    case entity.internal.casting do
      nil -> {:finished, entity}
      %Cast{phase: :channel_tick} = casting -> advance_channel(entity, casting, now, perception)
      casting -> advance_phase(entity, casting, now)
    end
  end

  def advance(entity, _now, _perception), do: {:idle, entity}

  def complete(%{internal: %Internal{casting: %Cast{} = casting}} = entity, now) when is_integer(now) do
    complete(entity, casting, now)
  end

  def complete(entity, now) when is_integer(now), do: entity

  def complete(%{internal: %Internal{} = internal} = entity, %Cast{} = casting, now) when is_integer(now) do
    entity = %{entity | internal: %{internal | casting: casting}}

    case advance(entity, max(now, Cast.launch_at(casting))) do
      {:waiting, entity, _delay_ms} -> entity
      {:finished, entity} -> entity
    end
  end

  def complete(entity, _casting, _now), do: entity

  def resolve_requirements(%{internal: %Internal{casting: cast}} = entity, %Cast{} = cast, requirements, now) do
    case Requirements.validate(entity, cast.spell, requirements, cast_options(cast)) do
      :ok ->
        targets =
          cast.targets
          |> LocationTargets.apply(requirements.locations)
          |> UnitTargets.item_selection(requirements.units, cast.cast_item_guid)

        complete(entity, %{cast | requirements: requirements, targets: targets}, now)

      {:error, reason} ->
        events = [Effects.spell_cast_failed(Cast.result_spell(cast), reason)]

        events =
          if reason == :no_edible_corpses,
            do: [Effects.clear_cooldown(entity.object.guid, cast.spell.id) | events],
            else: events

        entity |> cancel(now) |> Mount.cast_failed(cast.spell, reason, now) |> Effects.enqueue(events)
    end
  end

  def resolve_requirements(entity, _cast, _requirements, _now), do: entity

  defp advance_phase(entity, %Cast{ammunition: :pending}, _now), do: {:waiting, entity, 50}
  defp advance_phase(entity, %Cast{requirements: :pending}, _now), do: {:waiting, entity, 50}

  defp advance_phase(entity, %Cast{phase: :preparing} = casting, now) do
    if now >= Cast.launch_at(casting) do
      launch(entity, casting, now)
    else
      {:waiting, entity, Cast.launch_at(casting) - now}
    end
  end

  defp advance_phase(entity, %Cast{phase: :launch} = casting, now) do
    apply_launch(entity, casting, now)
  end

  defp advance_phase(entity, %Cast{phase: :impact} = casting, now) do
    apply_impact(entity, casting, now)
  end

  defp advance_phase(entity, %Cast{phase: :finish} = casting, now) do
    {:finished, finish(entity, casting, now)}
  end

  defp advance_phase(entity, %Cast{phase: :channel_tick} = casting, now), do: advance_channel(entity, casting, now, nil)

  defp advance_channel(entity, %Cast{} = casting, now, perception) do
    tick_at = if is_integer(casting.ends_at), do: min(now, casting.ends_at), else: now
    {entity, delay_ms} = channel_tick(entity, casting, tick_at, perception)

    case entity.internal.casting do
      %Cast{ends_at: ends_at} = casting when is_integer(ends_at) and now >= ends_at ->
        casting = Cast.transition(casting, :finish)
        entity |> put_cast(casting) |> advance_phase(casting, now)

      %Cast{} ->
        {:waiting, entity, delay_ms}

      nil ->
        {:finished, entity}
    end
  end

  defp launch(entity, %Cast{requirements: :unchecked} = casting, now) do
    if Requirements.required?(entity, casting.spell, cast_options(casting)) do
      casting = %{casting | requirements: :pending}

      entity =
        entity
        |> put_cast(casting)
        |> Effects.enqueue(%Effects.CheckCastRequirements{cast: casting, now: now})

      {:waiting, entity, 50}
    else
      launch(entity, %{casting | requirements: %Requirements{}}, now)
    end
  end

  defp launch(entity, %Cast{} = casting, now) do
    with :ok <- Posture.validate(entity, casting.spell, cast_options(casting)),
         :ok <- CasterState.validate(entity, casting.spell, now, cast_options(casting)),
         :ok <- Disarm.validate(entity, casting.spell),
         :ok <- validate_cast_target(entity, casting) do
      prepare_launch(entity, casting, now)
    else
      {:error, reason} ->
        entity =
          entity
          |> Effects.enqueue(Effects.spell_cast_failed(Cast.result_spell(casting), reason))
          |> cancel(now)

        {:finished, entity}
    end
  end

  defp cast_options(%Cast{} = cast), do: [triggered?: cast.triggered?, cast_item_guid: cast.cast_item_guid]

  defp prepare_launch(%Character{} = entity, %Cast{ammunition: :unpaid} = casting, now) do
    if Ammunition.required?(casting.spell) do
      casting = %{casting | ammunition: :pending}

      entity =
        entity
        |> put_cast(casting)
        |> Effects.enqueue(%Effects.LaunchRanged{kind: :cast, request: casting, now: now})

      {:waiting, entity, 50}
    else
      launch_ready(entity, casting, now)
    end
  end

  defp prepare_launch(entity, casting, now), do: launch_ready(entity, casting, now)

  defp launch_ready(entity, casting, now) do
    casting = casting |> Cast.transition(:launch) |> Cast.put_resolution(resolve(entity, casting))
    cost = casting.resolution.costs.power

    case Resources.validate_cast_cost(entity, cost.power_type, cost.amount) do
      :ok ->
        entity |> put_cast(casting) |> advance_phase(casting, now)

      {:error, reason} ->
        entity =
          entity
          |> Effects.enqueue(Effects.spell_cast_failed(Cast.result_spell(casting), reason))
          |> cancel(now)

        {:finished, entity}
    end
  end

  defp apply_launch(entity, %Cast{resolution: %CastResolution{} = resolution} = casting, now) do
    entity =
      entity
      |> spend_power_cost(resolution.costs.power, now)
      |> start_cooldown(casting, now)
      |> queue_cast_result(casting)
      |> queue_spell_go(casting, resolution.followups.packet_hits, resolution.misses)
      |> queue_launch_combat(casting, now)
      |> queue_consume_costs(resolution.costs)
      |> break_stealth(casting, now)
      |> interrupt_completion_auras(casting, now)
      |> PetLearning.used(casting.spell)
      |> queue_charge(casting)

    casting = Cast.transition(casting, :impact)
    entity |> put_cast(casting) |> advance_phase(casting, now)
  end

  defp apply_impact(entity, %Cast{resolution: %CastResolution{} = resolution} = casting, now) do
    entity =
      entity
      |> queue_area_effects(casting)
      |> queue_farsight(casting)
      |> queue_summon_objects(casting)
      |> queue_item_enchantments(casting)
      |> queue_item_transformation(casting)
      |> queue_feed_pet(casting)
      |> queue_open_object(casting)
      |> queue_object_actions(casting)
      |> queue_send_events(casting)
      |> queue_pickpocket(casting)
      |> queue_skinning(casting)
      |> queue_remove_insignia(casting)
      |> queue_disenchant(casting)
      |> release_paladin_seal(casting, resolution.hits, now)
      |> apply_initial_impacts(casting, now)
      |> consume_spell_modifiers(casting, now)
      |> cast_complete_procs(casting, now)
      |> CastingCombat.launch(casting, now)

    if Cast.channeled?(casting) do
      casting = casting |> Cast.transition(:channel_tick) |> CastMovement.anchor(entity)
      entity = entity |> put_cast(casting) |> start_channel(casting)

      if valid_channel_target?(entity, casting) do
        {:waiting, entity, Cast.next_channel_delay(casting, now)}
      else
        {:finished, stop_channel(entity, casting, :cancelled, now)}
      end
    else
      casting = Cast.transition(casting, :finish)
      entity |> put_cast(casting) |> advance_phase(casting, now)
    end
  end

  defp queue_launch_combat(entity, %Cast{resolution: resolution, spell: spell}, now) do
    target = resolution.followups.selected_unit_guid

    if is_integer(target) and target > 0 and (spell.speed > 0 or Spell.attribute?(spell, :active_threat)) do
      impact = Enum.find(resolution.impacts, &(&1.target_guid == target))

      Effects.enqueue(entity, %Effects.SpellLaunched{
        source_guid: entity.object.guid,
        target_guid: target,
        spell: spell,
        effect_indices: if(impact, do: impact.effect_indices, else: []),
        now: now
      })
    else
      entity
    end
  end

  defp finish(entity, %Cast{resolution: %CastResolution{} = resolution} = casting, now) do
    entity =
      entity
      |> queue_successful_finish_trigger(casting)
      |> queue_taming_rod_tame(casting)
      |> queue_quest_cast_credit(casting, resolution)
      |> CastingCombat.finish(casting.spell, Target.unit_guid(casting.targets))
      |> consume_unavoidable_finisher(casting, now)

    if Cast.channeled?(casting) do
      stop_channel(entity, casting, :completed, now)
    else
      cancel(entity, now)
    end
  end

  defp queue_quest_cast_credit(character, %Cast{triggered?: true}, _resolution), do: character

  defp queue_quest_cast_credit(%Character{} = character, %Cast{spell: %Spell{} = spell} = cast, resolution) do
    if OpenLock.spell?(spell) or Enum.any?(spell.effects, &(&1.type == :open_lock_item)),
      do: character,
      else: Effects.enqueue(character, quest_cast_credit(resolution, spell.id, object_guids(cast)))
  end

  defp queue_quest_cast_credit(entity, _casting, _resolution), do: entity

  defp quest_cast_credit(%CastResolution{hits: hits, followups: followups}, spell_id, objects \\ []) do
    targets = Enum.uniq(object_hit(followups.object_guid) ++ hits ++ objects)
    Effects.quest_cast_credit(targets, spell_id)
  end

  defp resolve(entity, %Cast{spell: %Spell{} = spell, targets: %Target{} = targets} = casting) do
    {resolved_targets, unit_plan} = resolve_targets(entity, casting)
    {hits, misses} = roll_spell_hits(entity, spell, resolved_targets)
    chain = Chain.plan(entity, spell, resolved_targets, hits)
    object_guid = Target.object_guid(targets)

    %CastResolution{
      hits: hits,
      misses: misses,
      costs: casting_costs(entity, casting),
      impacts: resolved_impacts(entity, spell, hits, misses, chain, unit_plan),
      effect_target_counts: UnitTargets.counts(unit_plan),
      followups: %Followups{
        packet_hits: Enum.uniq(hits ++ object_hit(object_guid) ++ object_guids(casting)),
        selected_unit_guid: selected_unit_guid(entity.object.guid, spell, targets, resolved_targets),
        object_guid: object_guid,
        item_guid: Target.item_guid(targets),
        ground_position: Target.ground_location(targets),
        area_position: area_effect_position(entity, spell, targets)
      }
    }
  end

  defp casting_costs(_entity, %Cast{triggered?: true}) do
    %Costs{
      power: %PowerCost{power_type: nil, amount: 0},
      channel_power: %PowerCost{power_type: nil, amount: 0},
      reagents: [],
      cast_item_guid: nil,
      modifier_holder_ids: []
    }
  end

  defp casting_costs(entity, %Cast{spell: spell} = casting) do
    %Costs{
      power: power_cost(entity, casting),
      channel_power: channel_power_cost(entity, casting),
      reagents: if(deferred_item_costs?(casting), do: [], else: spell.reagents || []),
      cast_item_guid: if(!deferred_item_costs?(casting), do: cast_item_cost(casting)),
      modifier_holder_ids: casting.modifier_holder_ids
    }
  end

  defp selected_unit_guid(caster, spell, %Target{selection: {:unit, guid}}, resolved) when caster != guid do
    if SpellMagnet.eligible?(spell), do: Enum.find(resolved, guid, &(&1 != caster)), else: guid
  end

  defp selected_unit_guid(_caster, _spell, targets, _resolved), do: Target.unit_guid(targets)

  defp resolved_impacts(entity, spell, hits, misses, chain, units) do
    if Insignia.spell?(spell) do
      []
    else
      entity
      |> unit_impacts(hits, misses)
      |> Enum.map(fn impact ->
        %{
          impact
          | chain_effects: if(chain, do: Map.get(chain, impact.target_guid, %{})),
            effect_indices: UnitTargets.indices(units, impact.target_guid)
        }
      end)
    end
  end

  defp unit_impacts(entity, hits, misses) do
    impacts = Enum.map(hits, &%Impact{target_guid: &1, target_role: target_role(entity, &1)})

    impacts ++
      Enum.map(misses, fn %{guid: guid} ->
        %Impact{target_guid: guid, target_role: target_role(entity, guid), hit_outcome: :resist}
      end)
  end

  defp empty_resolution(object_guid) do
    %CastResolution{
      hits: [],
      misses: [],
      costs: %Costs{
        power: %PowerCost{power_type: nil, amount: 0},
        channel_power: %PowerCost{power_type: nil, amount: 0},
        reagents: [],
        cast_item_guid: nil,
        modifier_holder_ids: []
      },
      impacts: [],
      followups: %Followups{
        packet_hits: object_hit(object_guid),
        selected_unit_guid: nil,
        object_guid: object_guid,
        item_guid: nil,
        ground_position: nil,
        area_position: nil
      }
    }
  end

  defp object_hit(guid) when is_integer(guid), do: [guid]
  defp object_hit(_guid), do: []

  defp object_guids(%Cast{requirements: %Requirements{objects: objects}}), do: ObjectTargets.guids(objects)
  defp object_guids(_cast), do: []

  defp cast_item_cost(%Cast{consume_item: true, cast_item_guid: item_guid}) when is_integer(item_guid), do: item_guid
  defp cast_item_cost(%Cast{}), do: nil

  defp deferred_item_costs?(%Cast{spell: spell, cast_item_guid: item_guid}) do
    ItemUse.deferred_costs?(spell, item_guid)
  end

  defp power_cost(entity, %Cast{spell: spell} = casting) do
    %PowerCost{power_type: spell.power_type, amount: Resources.power_cost(entity, spell, cast_options(casting))}
  end

  defp channel_power_cost(entity, %Cast{spell: %Spell{} = spell, channel_tick_ms: tick_ms}) do
    %PowerCost{power_type: spell.power_type, amount: Resources.channel_cost(entity, spell, tick_ms)}
  end

  defp spend_power_cost(entity, %PowerCost{} = cost, now) do
    Resources.spend_cost(entity, cost.power_type, cost.amount, now)
  end

  defp put_cast(%{internal: %Internal{} = internal} = entity, %Cast{} = casting) do
    %{entity | internal: %{internal | casting: casting}}
  end

  defp queue_successful_finish_trigger(%{object: %{guid: guid}, unit: %{level: level}} = character, %Cast{
         spell: %Spell{} = spell
       }) do
    case Semantics.rules(spell).finish_trigger_spell_id do
      spell_id when is_integer(spell_id) ->
        Effects.enqueue(character, Effects.trigger_spell(guid, level || 1, guid, spell_id, resolve_targets?: true))

      _none ->
        character
    end
  end

  defp queue_successful_finish_trigger(character, _casting), do: character

  defp queue_taming_rod_tame(
         %{object: %{guid: guid}, unit: %{level: level}} = character,
         %Cast{spell: %Spell{} = spell} = casting
       ) do
    with true <- Cast.channeled?(casting),
         tame_id when is_integer(tame_id) <- Hunter.taming_rod_tame(spell),
         beast_guid when beast_guid > 0 and beast_guid != guid <- channel_cleanup_target_guid(character, casting) do
      Effects.enqueue(
        character,
        Effects.trigger_spell(guid, level || 1, beast_guid, tame_id,
          resolve_targets?: true,
          requires_living_target?: true
        )
      )
    else
      _not_taming -> character
    end
  end

  defp release_paladin_seal(character, %Cast{spell: %Spell{} = spell}, [target_guid | _rest], now) do
    Paladin.release_seal(character, spell, target_guid, now)
  end

  defp release_paladin_seal(character, _casting, _hits, _now), do: character

  defp queue_charge(character, %Cast{
         spell: %Spell{} = spell,
         resolution: %CastResolution{followups: %Followups{selected_unit_guid: unit_guid}}
       }) do
    if is_integer(unit_guid) and unit_guid > 0 and Enum.any?(spell.effects, &(&1.type == :charge)) do
      Effects.enqueue(character, Effects.charge(unit_guid, attack_on_arrival?: Charge.attack_on_arrival?(spell)))
    else
      character
    end
  end

  defp consume_spell_modifiers(
         character,
         %Cast{resolution: %CastResolution{costs: %Costs{modifier_holder_ids: [_ | _] = spell_ids}}},
         now
       ) do
    {character, events} = AuraCore.spend_spell_charges(character, spell_ids, now)
    Effects.enqueue(character, events)
  end

  defp consume_spell_modifiers(character, %Cast{}, _now), do: character

  defp cast_complete_procs(character, %Cast{spell: spell} = cast, now) do
    target = cast.resolution.followups.selected_unit_guid || character.object.guid
    context = cast.trigger_context || %CastContext{caster_guid: character.object.guid}
    context = %{context | triggered?: cast.triggered?, cast_item_guid: cast.cast_item_guid}

    {character, events} =
      AuraCore.reactions(character, :spell_cast_completed, %{
        spell: spell,
        proc_type: Proc.cast_type(spell),
        proc_origin: ProcOrigin.classify(spell, context),
        outcome: :cast_end,
        victim_guid: target,
        now: now
      })

    Effects.enqueue(character, events)
  end

  defp consume_unavoidable_finisher(character, %Cast{spell: %Spell{} = spell}, now) do
    if Scripts.finisher?(spell) and not Spell.melee_ability?(spell) do
      Reactive.consume_combo(character, now)
    else
      character
    end
  end

  defp queue_open_object(
         character,
         %Cast{
           spell: %Spell{} = spell,
           cast_item_guid: cast_item_guid,
           resolution: %CastResolution{followups: %Followups{object_guid: object_guid, item_guid: item_guid}}
         } = casting
       ) do
    lock_target = object_guid || item_guid

    cond do
      is_integer(object_guid) and Enum.any?(spell.effects, &(&1.type == :open_lock_item)) ->
        Effects.enqueue(character, %Effects.OpenGameObject{
          target_guid: object_guid,
          spell_id: spell.id,
          range_yards: spell.range_yards
        })

      is_integer(lock_target) and OpenLock.spell?(spell) ->
        Effects.enqueue(character, %Effects.OpenLock{
          target_guid: lock_target,
          spell: spell,
          cast_item_guid: cast_item_guid,
          success_events: opening_success_events(character, casting)
        })

      true ->
        character
    end
  end

  defp opening_success_events(character, %Cast{spell: spell, resolution: resolution} = casting) do
    [
      Effects.spell_cast_result(Cast.result_spell(casting).id),
      Effects.spell_go(
        character.object.guid,
        spell.id,
        resolution.followups.packet_hits,
        launch_targets(casting),
        casting.cast_item_guid,
        resolution.misses
      ),
      quest_cast_credit(resolution, spell.id)
    ]
  end

  defp queue_object_actions(entity, %Cast{spell: spell, requirements: %Requirements{objects: objects}}),
    do: Effects.enqueue(entity, ObjectTargets.actions(spell, objects))

  defp queue_object_actions(entity, _cast), do: entity

  defp queue_send_events(%{object: %{guid: guid}} = entity, %Cast{spell: spell} = casting),
    do: Effects.enqueue(entity, SendEvent.cast_events(spell, guid, guid, send_event_target(entity, casting)))

  defp send_event_target(entity, %Cast{requirements: requirements, resolution: %CastResolution{followups: followups}}) do
    SendEvent.target(
      focus_guid(requirements),
      [followups.object_guid],
      followups.selected_unit_guid,
      entity.object.guid
    )
  end

  defp focus_guid(%Requirements{focus: %{guid: guid}}), do: guid
  defp focus_guid(_requirements), do: nil

  defp queue_feed_pet(%Character{} = character, %Cast{
         spell: %Spell{range_yards: range_yards, effects: effects},
         resolution: %CastResolution{followups: %Followups{item_guid: item_guid}}
       }) do
    pet_guid = Companion.summon_guid(character)

    case {pet_guid, item_guid, Enum.find(effects, &(&1.type == :feed_pet and is_integer(&1.trigger_spell_id)))} do
      {pet_guid, item_guid, %Spell.Effect{trigger_spell_id: trigger_spell_id}}
      when is_integer(pet_guid) and pet_guid > 0 and is_integer(item_guid) ->
        Effects.enqueue(character, Effects.feed_pet(item_guid, pet_guid, trigger_spell_id, range_yards))

      _ ->
        character
    end
  end

  defp queue_feed_pet(character, _casting), do: character

  defp queue_pickpocket(%Character{} = character, %Cast{spell: spell, resolution: resolution}) do
    if Pickpocket.spell?(spell) do
      effects =
        for guid <- resolution.hits,
            guid != character.object.guid,
            do: %Effects.PickPocket{target_guid: guid, spell_id: spell.id}

      Effects.enqueue(character, effects)
    else
      character
    end
  end

  defp queue_pickpocket(character, _casting), do: character

  defp queue_skinning(%Character{} = character, %Cast{spell: spell, resolution: resolution}) do
    if Enum.any?(spell.effects, &(&1.type == :skinning)) do
      effects = for guid <- resolution.hits, do: %Effects.SkinCorpse{target_guid: guid, spell_id: spell.id}
      Effects.enqueue(character, effects)
    else
      character
    end
  end

  defp queue_skinning(character, _casting), do: character

  defp queue_remove_insignia(%Character{} = character, %Cast{spell: spell, targets: targets}) do
    if Insignia.spell?(spell),
      do: Effects.enqueue(character, %Effects.RemoveInsignia{targets: targets, spell_id: spell.id}),
      else: character
  end

  defp queue_remove_insignia(entity, _casting), do: entity

  defp queue_disenchant(%Character{} = character, %Cast{
         spell: spell,
         resolution: %CastResolution{followups: %Followups{item_guid: guid}}
       })
       when is_integer(guid) do
    if Enum.any?(spell.effects, &(&1.type == :disenchant)) do
      Effects.enqueue(character, %Effects.DisenchantItem{target_guid: guid, spell_id: spell.id})
    else
      character
    end
  end

  defp queue_disenchant(character, _casting), do: character

  defp queue_item_transformation(%Character{} = character, %Cast{spell: spell, cast_item_guid: guid})
       when is_integer(guid) and guid > 0 do
    events =
      for %Spell.Effect{type: :summon_change_item, misc_value: entry} <- spell.effects,
          is_integer(entry) and entry > 0,
          do: %Effects.TransformItem{cast_item_guid: guid, spell: spell, item_id: entry}

    Effects.enqueue(character, events)
  end

  defp queue_item_transformation(character, _casting), do: character

  defp queue_item_enchantments(%Character{player: player} = character, %Cast{
         spell: %Spell{} = spell,
         cast_item_guid: cast_item_guid,
         resolution: %CastResolution{followups: %Followups{item_guid: target_item_guid}}
       }) do
    item_guid = Enchantments.target_guid(player, spell, target_item_guid)

    events =
      for %Spell.Effect{type: type} = effect <- spell.effects,
          type in [:enchant_item, :enchant_item_temporary],
          is_integer(item_guid) do
        %{Effects.enchant_item(item_guid, spell, effect) | cast_item_guid: cast_item_guid}
      end

    Effects.enqueue(character, events)
  end

  defp queue_item_enchantments(character, %Cast{
         spell: %Spell{} = spell,
         resolution: %CastResolution{followups: %Followups{item_guid: item_guid}}
       }) do
    events =
      for %Spell.Effect{type: :enchant_item_temporary} = effect <- spell.effects,
          is_integer(item_guid) do
        Effects.enchant_item(item_guid, spell, effect)
      end

    Effects.enqueue(character, events)
  end

  defp break_stealth(character, %Cast{spell: %Spell{} = spell} = casting, now) do
    {character, events} =
      cond do
        failure_breaks_stealth?(casting) ->
          AuraCore.remove_aura_types(character, [:mod_stealth], now)

        Spell.harmful?(spell) and not preserves_stealth?(casting) ->
          AuraCore.remove_with_interrupt_flags(
            character,
            AuraCore.interrupt_mask(:cast),
            now,
            preserved_aura_types(spell, false)
          )

        true ->
          {character, []}
      end

    Effects.enqueue(character, events)
  end

  defp failure_breaks_stealth?(%Cast{spell: spell, resolution: %CastResolution{misses: [_ | _]}}) do
    Spell.attribute?(spell, :failure_breaks_stealth)
  end

  defp failure_breaks_stealth?(_casting), do: false

  defp preserves_stealth?(%Cast{} = cast), do: cast.triggered? or cast.preserve_stealth?

  defp interrupt_completion_auras(entity, %Cast{triggered?: true}, _now), do: entity

  defp interrupt_completion_auras(entity, %Cast{} = cast, now) do
    interrupt_action_auras(entity, :action_complete, cast.spell, now, preserves_stealth?(cast))
  end

  defp interrupt_action_auras(entity, action, spell, now, preserve_stealth?) do
    preserved_types = preserved_aura_types(spell, preserve_stealth?)

    {entity, events} =
      AuraCore.remove_with_interrupt_flags(entity, action_interrupt_mask(action, spell), now, preserved_types)

    Effects.enqueue(entity, events)
  end

  defp preserved_aura_types(spell, preserve_stealth?) do
    stealth = if preserve_stealth?, do: [:mod_stealth], else: []
    if Spell.attribute?(spell, :allow_while_invisible), do: [:mod_invisibility | stealth], else: stealth
  end

  defp action_interrupt_mask(:action_complete, spell) do
    mask = AuraCore.interrupt_mask(:action_complete)
    if Spell.targets_hostile_units?(spell), do: Bitwise.bor(mask, AuraCore.interrupt_mask(:attack)), else: mask
  end

  defp action_interrupt_mask(action, _spell), do: AuraCore.interrupt_mask(action)

  def cancel(%{internal: %Internal{} = internal} = character, now) do
    character = reset_preparing_gcd(character, internal.casting)

    case internal.casting do
      %Cast{channel_ms: channel_ms} = casting when is_integer(channel_ms) and (channel_ms > 0 or channel_ms == -1) ->
        stop_channel(character, casting, :cancelled, now)

      _ ->
        %{character | internal: %{character.internal | casting: nil}}
    end
  end

  def cancel(character, _now), do: character

  defp reset_preparing_gcd(character, %Cast{phase: phase, triggered?: false, spell: spell})
       when phase in [:preparing, :launch], do: Cooldowns.reset_gcd(character, spell)

  defp reset_preparing_gcd(character, _casting), do: character

  def interrupt(%{internal: %Internal{casting: %Cast{} = cast}} = entity, now) do
    entity
    |> cancel(now)
    |> Effects.enqueue(Effects.spell_cast_failed(Cast.result_spell(cast), :interrupted))
  end

  def interrupt(entity, _now), do: entity

  def interrupt_channel(%{internal: %Internal{casting: %Cast{spell: %Spell{} = spell} = cast}} = entity, flags, now)
      when is_integer(flags) do
    if Cast.channeled?(cast) and Bitwise.band(spell.channel_interrupt_flags || 0, flags) != 0,
      do: interrupt(entity, now),
      else: entity
  end

  def interrupt_channel(entity, _flags, _now), do: entity

  def interrupt_movement(%{internal: %Internal{casting: %Cast{} = cast}} = entity, now) do
    if CastMovement.interrupts?(entity, cast) do
      entity
      |> cancel(now)
      |> Effects.enqueue(Effects.spell_cast_failed(Cast.result_spell(cast), :moving))
    else
      entity
    end
  end

  def interrupt_movement(entity, _now), do: entity

  def reconcile_channel_auras(
        %{
          object: %{guid: guid},
          internal: %{casting: %Cast{phase: :channel_tick, spell: spell, ends_at: ends_at}},
          unit: %{auras: holders}
        } = entity,
        removed,
        cause,
        now
      ) do
    matching? = &(&1.spell.id == spell.id and &1.caster_guid == guid)
    interrupted? = Enum.any?(removed, &(matching?.(&1) and channel_aura_interrupted?(&1, cause, ends_at)))

    if interrupted? and not Enum.any?(holders, matching?), do: cancel(entity, now), else: entity
  end

  def reconcile_channel_auras(entity, _removed, _cause, _now), do: entity

  defp channel_aura_interrupted?(%Holder{expires_at: expires_at}, :expired, ends_at)
       when is_integer(expires_at) and is_integer(ends_at) and expires_at >= ends_at, do: false

  defp channel_aura_interrupted?(_holder, _cause, _ends_at), do: true

  def start_game_object_channel(
        %{internal: %Internal{} = internal, unit: unit, object: %{guid: guid}} = character,
        game_object_guid,
        %Spell{id: spell_id} = spell,
        duration_ms,
        now
      )
      when is_integer(game_object_guid) and is_integer(duration_ms) and duration_ms > 0 and is_integer(now) do
    spell = %{spell | duration_ms: duration_ms, attributes: MapSet.put(spell.attributes, :channeled)}

    casting =
      spell
      |> Cast.new(Target.object(game_object_guid), now)
      |> Cast.transition(:launch)
      |> Cast.put_resolution(empty_resolution(game_object_guid))
      |> Cast.transition(:impact)
      |> Cast.transition(:channel_tick)
      |> CastMovement.anchor(character)

    %{
      character
      | internal: %{
          internal
          | casting: casting,
            channel_game_object_guid: game_object_guid,
            channel_game_object_owned?: false
        },
        unit: %{unit | channel_spell: spell_id, channel_object: game_object_guid}
    }
    |> Entity.mark_broadcast_update()
    |> Effects.enqueue(Effects.channel_start(guid, spell_id, duration_ms))
  end

  def start_game_object_channel(character, _game_object_guid, _spell, _duration_ms, _now), do: character

  def finish_game_object_channel(
        %{internal: %Internal{channel_game_object_guid: game_object_guid, casting: %Cast{} = casting}} = character,
        game_object_guid,
        now
      ) do
    stop_channel(character, casting, :completed, now)
  end

  def finish_game_object_channel(character, _game_object_guid, _now), do: character

  defp start_channel(
         %{object: %{guid: guid}, unit: unit} = character,
         %Cast{spell: %Spell{id: spell_id}, channel_ms: duration_ms} = casting
       )
       when is_integer(guid) and is_integer(duration_ms) and (duration_ms > 0 or duration_ms == -1) do
    channel_object = channel_target_guid(character, casting)

    %{character | unit: %{unit | channel_spell: spell_id, channel_object: channel_object}}
    |> Entity.mark_broadcast_update()
    |> Effects.enqueue(Effects.channel_start(guid, spell_id, duration_ms))
    |> queue_channel_start_trigger(casting.spell)
  end

  defp start_channel(character, _casting), do: character

  defp queue_channel_start_trigger(character, spell) do
    case Semantics.rules(spell).channel_start_trigger_spell_id do
      nil ->
        character

      spell_id ->
        Effects.enqueue(
          character,
          Effects.trigger_spell(character.object.guid, character.unit.level || 1, character.object.guid, spell_id,
            triggered_by_spell_id: spell.id
          )
        )
    end
  end

  defp channel_target_guid(
         %{object: %{guid: guid}, unit: %{target: target}} = character,
         %Cast{spell: %Spell{effects: effects}, targets: %Target{} = targets} = casting
       ) do
    unit_guid = Target.unit_guid(targets)
    pet_guid = if is_struct(character, Character), do: Companion.summon_guid(character)

    case pet_channel_target(pet_guid, effects) do
      nil -> preferred_channel_target(guid, unit_guid, aura_hit(casting, guid), target)
      pet_guid -> pet_guid
    end
  end

  defp channel_target_guid(_character, _casting), do: 0

  defp pet_channel_target(pet_guid, effects) when is_integer(pet_guid) and pet_guid > 0 do
    if Enum.any?(effects, &(&1.implicit_target_a == :pet or &1.implicit_target_b == :pet)), do: pet_guid
  end

  defp pet_channel_target(_pet_guid, _effects), do: nil

  defp preferred_channel_target(self_guid, unit_guid, aura_hit, target) do
    cond do
      is_integer(unit_guid) and unit_guid > 0 and unit_guid != self_guid -> unit_guid
      is_integer(aura_hit) -> aura_hit
      is_integer(target) and target > 0 and target != self_guid -> target
      true -> 0
    end
  end

  defp aura_hit(%Cast{spell: %Spell{} = spell, resolution: %CastResolution{hits: hits}}, self_guid) do
    if Spell.target_dependent_channel?(spell), do: Enum.find(hits, &(is_integer(&1) and &1 != self_guid))
  end

  defp aura_hit(%Cast{}, _self_guid), do: nil

  defp stop_channel(
         %{object: %{guid: user_guid}, internal: %Internal{} = internal} = character,
         %Cast{} = casting,
         reason,
         now
       ) do
    channel_game_object_guid = internal.channel_game_object_guid
    channel_game_object_owned? = internal.channel_game_object_owned?
    character = %{character | internal: %{internal | casting: nil}}
    {character, aura_events} = channel_aura_events(character, casting, reason, now)
    {character, cooldown_events} = cancel_ritual_cooldown(character, casting, reason, now)

    character = %{
      character
      | internal: %{
          character.internal
          | casting: nil,
            channel_game_object_guid: nil,
            channel_game_object_owned?: nil
        },
        unit: %{character.unit | channel_object: 0, channel_spell: 0}
    }

    object_events = channel_object_events(channel_game_object_guid, channel_game_object_owned?, user_guid, reason)

    events =
      case character do
        %{object: %{guid: guid}} when is_integer(guid) ->
          [Effects.channel_update(guid, 0)]

        _ ->
          []
      end

    character
    |> Entity.mark_broadcast_update()
    |> Effects.enqueue(aura_events ++ cooldown_events ++ object_events ++ events)
  end

  defp stop_channel(%{internal: %Internal{} = internal} = character, %Cast{}, _reason, _now) do
    %{character | internal: %{internal | casting: nil}}
  end

  defp cancel_ritual_cooldown(character, %Cast{spell: spell}, :cancelled, now) do
    entry = Cooldowns.pending(character, spell.id)

    if entry && Enum.any?(spell.effects, &(&1.type == :trans_door)) do
      event = %Effects.ActivateCooldown{
        target_guid: character.object.guid,
        spell_id: spell.id,
        started_at: entry.started_at,
        cancel?: true
      }

      Cooldowns.handle_event(character, event, now)
    else
      {character, []}
    end
  end

  defp cancel_ritual_cooldown(character, _casting, _reason, _now), do: {character, []}

  defp channel_object_events(_guid, _owned?, _user_guid, :completed), do: []

  defp channel_object_events(guid, true, _user_guid, :cancelled) when is_integer(guid) do
    [Effects.despawn_entity(guid)]
  end

  defp channel_object_events(guid, false, user_guid, :cancelled) when is_integer(guid) do
    [Effects.leave_ritual(guid, user_guid)]
  end

  defp channel_object_events(_guid, _owned?, _user_guid, _reason), do: []

  defp channel_aura_events(character, _casting, :completed, _now), do: {character, []}
  defp channel_aura_events(character, casting, :cancelled, now), do: remove_channel_auras(character, casting, now)

  defp remove_channel_auras(%{object: %{guid: guid}} = character, %Cast{spell: %Spell{id: spell_id}} = casting, now) do
    target_guid = channel_cleanup_target_guid(character, casting)
    {character, events} = AuraCore.remove_source_spell(character, spell_id, guid, now)

    remote_events =
      if target_guid > 0 and target_guid != guid do
        [Effects.remove_aura(guid, target_guid, spell_id)]
      else
        []
      end

    {character, events ++ remote_events ++ [Effects.despawn_area_effects(spell_id)]}
  end

  defp remove_channel_auras(character, _casting, _now), do: {character, []}

  defp channel_cleanup_target_guid(%{unit: %{channel_object: guid}}, _casting) when is_integer(guid) and guid > 0,
    do: guid

  defp channel_cleanup_target_guid(character, casting), do: channel_target_guid(character, casting)

  defp queue_area_effects(
         character,
         %Cast{spell: %Spell{} = spell, resolution: %CastResolution{followups: %Followups{area_position: position}}} =
           casting
       ) do
    case position do
      nil ->
        character

      position ->
        events =
          for %Spell.Effect{type: :persistent_area_aura} = effect <- spell.effects do
            radius = Radius.effect(effect, Modifiers.snapshot(character, spell), 8.0)
            %{Effects.spawn_area_effect(spell, effect, position, area_duration(casting, spell)) | radius_yards: radius}
          end

        Effects.enqueue(character, events)
    end
  end

  defp queue_area_effects(character, _casting), do: character

  defp queue_farsight(character, %Cast{
         spell: %Spell{} = spell,
         resolution: %CastResolution{followups: %Followups{ground_position: position}}
       }) do
    if Enum.any?(spell.effects, &(&1.type == :add_farsight)) do
      case position do
        {x, y, z} -> Effects.enqueue(character, Effects.spawn_farsight(spell, {x, y, z}, spell.duration_ms || 0))
        _ -> character
      end
    else
      character
    end
  end

  defp queue_farsight(character, _casting), do: character

  defp area_effect_position(character, %Spell{} = spell, %Target{} = targets) do
    Target.ground_location(targets) || caster_area_position(character, spell)
  end

  defp area_effect_position(_character, _spell, _targets), do: nil

  defp caster_area_position(%{movement_block: %{position: {x, y, z, _o}}}, %Spell{effects: effects}) do
    if Enum.any?(effects, &(&1.implicit_target_a == :caster_destination or &1.implicit_target_b == :caster_destination)) do
      {x, y, z}
    end
  end

  defp caster_area_position(_character, _spell), do: nil

  defp area_duration(%Cast{channel_ms: channel_ms}, _spell) when is_integer(channel_ms) and channel_ms > 0,
    do: channel_ms

  defp area_duration(_casting, %Spell{duration_ms: duration_ms}) when is_integer(duration_ms) and duration_ms > 0,
    do: duration_ms

  defp area_duration(_casting, _spell), do: 8_000

  defp queue_summon_objects(
         character,
         %Cast{
           spell: %Spell{} = spell,
           resolution: %CastResolution{followups: %Followups{selected_unit_guid: selected_unit_guid}}
         } = casting
       ) do
    target_guid = character.unit.target || selected_unit_guid

    events =
      for %Spell.Effect{type: :trans_door, misc_value: entry, implicit_target_a: target} <- spell.effects,
          target != :caster_fishing_spot,
          is_integer(entry) and entry > 0 do
        beacon? = Beacon.entry?(entry)

        Effects.summon_game_object(entry, if(beacon?, do: 0, else: area_duration(casting, spell)),
          owned?: not beacon?,
          ritual_target_guid: target_guid,
          spell_id: spell.id,
          position: summoned_object_position(character, casting.targets)
        )
      end

    Effects.enqueue(character, events)
  end

  defp summoned_object_position(%{movement_block: %{position: {_, _, _, orientation}}}, %Target{
         destination_location: {x, y, z}
       }), do: {x, y, z, orientation}

  defp summoned_object_position(_character, _targets), do: nil

  defp queue_consume_costs(character, %Costs{} = costs) do
    character
    |> queue_reagents(costs.reagents)
    |> queue_cast_item(costs.cast_item_guid)
  end

  defp queue_reagents(character, [_ | _] = reagents) do
    Effects.enqueue(character, Effects.consume_reagents(reagents))
  end

  defp queue_reagents(character, _reagents), do: character

  defp queue_cast_item(character, item_guid) when is_integer(item_guid) do
    Effects.enqueue(character, Effects.consume_cast_item(item_guid))
  end

  defp queue_cast_item(character, _item_guid), do: character

  defp start_cooldown(character, %Cast{triggered?: true}, _now), do: character

  defp start_cooldown(character, %Cast{spell: %Spell{} = spell, cast_item_id: item_id}, now) do
    Cooldowns.start(character, spell, now, item_id)
  end

  defp start_cooldown(character, _casting, _now), do: character

  defp queue_cast_result(character, %Cast{triggered?: true}), do: character

  defp queue_cast_result(character, %Cast{spell: %Spell{} = spell} = cast) do
    if OpenLock.spell?(spell),
      do: character,
      else: Effects.enqueue(character, Effects.spell_cast_result(Cast.result_spell(cast).id))
  end

  defp queue_cast_result(character, _casting), do: character

  defp channel_tick(%{internal: %Internal{}} = character, %Cast{} = casting, now, perception) do
    cond do
      channel_target_lost?(character, casting, perception) ->
        {stop_channel(character, casting, :cancelled, now), 50}

      is_integer(casting.next_channel_tick_at) and now >= casting.next_channel_tick_at ->
        pay_and_apply_channel_tick(character, casting, now)

      true ->
        {character, Cast.next_channel_delay(casting, now)}
    end
  end

  defp channel_tick(character, casting, now, _perception), do: {character, Cast.next_channel_delay(casting, now)}

  defp pay_and_apply_channel_tick(character, %Cast{} = casting, now) do
    cost = casting.resolution.costs.channel_power

    if Resources.can_pay_cost?(character, cost.power_type, cost.amount) do
      character =
        character
        |> spend_power_cost(cost, now)
        |> apply_channel_tick_effects(casting, now)

      casting = Cast.advance_channel_tick(casting, now)
      delay_ms = Cast.next_channel_delay(casting, now)
      {%{character | internal: %{character.internal | casting: casting}}, delay_ms}
    else
      {stop_channel(character, casting, :cancelled, now), 50}
    end
  end

  defp valid_channel_target?(%{object: %{guid: self_guid}} = character, %Cast{
         spell: %Spell{} = spell,
         targets: %Target{} = targets,
         resolution: %CastResolution{hits: hits}
       }) do
    if Spell.target_dependent_channel?(spell) do
      case pet_channel_target(character.unit.channel_object, spell.effects) || Target.unit_guid(targets) do
        guid when is_integer(guid) and guid > 0 and guid != self_guid -> guid in hits
        _self_or_none -> hits != []
      end
    else
      true
    end
  end

  defp valid_channel_target?(_character, _casting), do: true

  defp channel_target_lost?(_character, _casting, nil), do: false

  defp channel_target_lost?(character, %Cast{spell: %Spell{} = spell} = casting, %Perception{} = perception) do
    case unit_channel_target_guid(character, casting) do
      guid when is_integer(guid) and guid > 0 ->
        metadata = Perception.metadata(perception, guid) || %{}

        match?(%{alive?: false}, metadata) or
          not CastValidation.channel_in_range?(
            character,
            spell,
            channel_target_info(character, guid, spell, metadata, perception)
          )

      _none ->
        false
    end
  end

  defp channel_target_lost?(_character, _casting, _perception), do: false

  defp channel_target_info(%{object: %{guid: self_guid}}, guid, %Spell{} = spell, metadata, perception) do
    hostile? =
      case metadata do
        %{faction_template: _faction_template} ->
          Hostility.hostile?(Perception.actor(perception, self_guid), Perception.actor(perception, guid))

        _unknown ->
          Spell.harmful?(spell)
      end

    metadata
    |> Map.take([:combat_reach, :faction_template])
    |> Map.put(:position, Perception.position(perception, guid))
    |> Map.put(:hostile?, hostile?)
  end

  defp unit_channel_target_guid(%{unit: %{channel_object: guid}}, %Cast{}) when is_integer(guid) and guid > 0, do: guid

  defp unit_channel_target_guid(_character, %Cast{targets: %Target{} = targets}), do: Target.unit_guid(targets)
  defp unit_channel_target_guid(_character, _casting), do: nil

  defp validate_cast_target(character, %Cast{spell: spell, targets: targets} = casting) do
    cond do
      Insignia.spell?(spell) ->
        case TargetResolver.insignia_target(character, spell, targets) do
          {:ok, _guid} -> :ok
          error -> error
        end

      Spell.resurrect_spell?(spell) ->
        case TargetResolver.resurrection_target(character, spell, targets) do
          {:ok, _guid} -> :ok
          error -> error
        end

      true ->
        if cast_target_visible?(character, casting), do: :ok, else: {:error, :line_of_sight}
    end
  end

  defp cast_target_visible?(%{object: %{guid: self_guid}} = character, %Cast{
         spell: %Spell{} = spell,
         targets: %Target{} = targets
       }) do
    unit_guid = Target.unit_guid(targets)

    if is_integer(unit_guid) and unit_guid > 0 and unit_guid != self_guid do
      Spell.attribute?(spell, :ignore_line_of_sight) or TargetResolver.line_of_sight?(character, unit_guid)
    else
      true
    end
  end

  defp cast_target_visible?(_character, _casting), do: true

  defp queue_spell_go(character, casting, targets, misses)

  defp queue_spell_go(
         %{object: %{guid: guid}} = character,
         %Cast{spell: %Spell{id: spell_id} = spell} = casting,
         targets,
         misses
       )
       when is_integer(guid) do
    {targets, misses} =
      if Spell.reflectable?(spell), do: {targets ++ Enum.map(misses, & &1.guid), []}, else: {targets, misses}

    if OpenLock.spell?(spell) do
      character
    else
      Effects.enqueue(
        character,
        Effects.spell_go(guid, spell_id, targets, launch_targets(casting), casting.cast_item_guid, misses)
      )
    end
  end

  defp queue_spell_go(character, _casting, _targets, _misses), do: character

  defp launch_targets(%Cast{
         targets: %Target{selection: {:unit, _}} = targets,
         resolution: %CastResolution{followups: %Followups{selected_unit_guid: guid}}
       })
       when is_integer(guid) do
    %{targets | selection: {:unit, guid}}
  end

  defp launch_targets(%Cast{targets: targets}), do: targets

  @spell_miss_reason_miss 1
  @spell_miss_reason_resist 2

  defp roll_spell_hits(_caster, %Spell{dmg_class: class}, targets) when class in [0, 2, 3], do: {targets, []}

  defp roll_spell_hits(%{object: %{guid: caster_guid}} = caster, %Spell{} = spell, targets) do
    if Spell.harmful?(spell) do
      {hits, missed} =
        Enum.split_with(targets, fn target_guid ->
          target_guid == caster_guid or spell_hits_target?(caster, target_guid, spell)
        end)

      {hits, Enum.map(missed, &%{guid: &1, reason: spell_miss_reason(spell)})}
    else
      {targets, []}
    end
  end

  defp roll_spell_hits(_caster, _spell, targets), do: {targets, []}

  defp spell_hits_target?(caster, target_guid, %Spell{} = spell) do
    case TargetResolver.hit_defense(caster, target_guid) do
      :unattackable -> true
      defense -> SpellResist.spell_hit?(caster, spell, defense, Guid.type_id(target_guid) == :player)
    end
  end

  defp spell_miss_reason(%Spell{dmg_class: 1}), do: @spell_miss_reason_resist
  defp spell_miss_reason(%Spell{school: :physical}), do: @spell_miss_reason_miss
  defp spell_miss_reason(%Spell{school: 0}), do: @spell_miss_reason_miss
  defp spell_miss_reason(_spell), do: @spell_miss_reason_resist

  defp apply_initial_impacts(character, %Cast{spell: %Spell{} = spell} = casting, now) do
    case Enum.reject(spell.effects, &(&1.type == :persistent_area_aura)) do
      [] when spell.effects != [] ->
        character

      effects ->
        rolls = (casting.trigger_context || %CastContext{}).rolls

        effects =
          effects
          |> Enum.reject(&Spell.channel_ticked_effect?(spell, &1))
          |> Scripts.chosen_effects(spell, rolls)

        apply_impacts(character, %{casting | spell: %{spell | effects: effects}}, casting.resolution.impacts, now)
    end
  end

  defp apply_channel_tick_effects(
         character,
         %Cast{spell: %Spell{} = spell, resolution: %CastResolution{impacts: impacts}} = casting,
         now
       ) do
    case Spell.channel_ticked_effects(spell) do
      [] ->
        character

      tick_effects ->
        hits = Enum.filter(impacts, &(&1.hit_outcome == :hit))
        apply_impacts(character, %{casting | spell: %{spell | effects: tick_effects}}, hits, now, false)
    end
  end

  defp apply_channel_tick_effects(character, _casting, _now), do: character

  defp apply_impacts(character, casting, impacts, now, target_triggers? \\ true)

  defp apply_impacts(
         %{object: %{guid: caster_guid}} = character,
         %Cast{spell: %Spell{} = spell} = casting,
         impacts,
         now,
         target_triggers?
       )
       when is_integer(caster_guid) and is_list(impacts) do
    Enum.reduce(impacts, character, fn %Impact{target_guid: target_guid, target_role: target_role} = impact, caster ->
      context = casting.trigger_context || CastContext.from_caster(caster, spell, target_guid)

      context = %{
        context
        | cast_item_guid: casting.cast_item_guid,
          power_cost: if(target_triggers?, do: casting.resolution.costs.power),
          triggered?: casting.triggered?,
          target_guid: target_guid,
          target_triggers: if(target_triggers?, do: context.target_triggers, else: []),
          cooldown_started_at: cooldown_started_at(caster, spell.id),
          selected_target_guid: casting.resolution.followups.selected_unit_guid,
          destination_position: Target.ground_location(casting.targets),
          target_hostile?: if(target_guid == caster_guid, do: false),
          target_role: target_role,
          effect_indices: impact.effect_indices,
          effect_target_counts: casting.resolution.effect_target_counts,
          chain_effects: impact.chain_effects,
          hit_outcome: impact.hit_outcome
      }

      dispatch_to_target(caster, context, spell, target_guid, now)
    end)
  end

  defp apply_impacts(character, _casting, _impacts, _now, _target_triggers?), do: character

  defp cooldown_started_at(caster, spell_id) do
    case Cooldowns.pending(caster, spell_id) do
      nil -> nil
      entry -> entry.started_at
    end
  end

  defp target_role(%{object: %{guid: guid}}, guid), do: :caster

  defp target_role(%Character{} = caster, target_guid) do
    if Companion.summon_guid(caster) == target_guid, do: :pet, else: :other
  end

  defp target_role(_caster, _target_guid), do: :other

  defp dispatch_to_target(character, %CastContext{caster_guid: caster_guid} = context, spell, target_guid, now)
       when target_guid == caster_guid do
    if Heartbeat.spell?(spell) or FeignDeath.spell?(spell) or
         Enum.any?(spell.effects, &(&1.type == :dispel)) do
      Effects.enqueue(character, Effects.deliver_spell(target_guid, context, spell))
    else
      {character, events} = SpellEffect.receive(character, context, spell, now)
      Effects.enqueue(character, events)
    end
  end

  defp dispatch_to_target(character, %CastContext{} = context, spell, target_guid, _now) when is_integer(target_guid) do
    hostility_check = [area?: true, allow_dead?: Spell.attribute?(spell, :allow_dead_target)]
    Effects.enqueue(character, Effects.deliver_spell(target_guid, context, spell, hostility_check: hostility_check))
  end

  defp dispatch_to_target(character, _context, _spell, _target_guid, _now), do: character

  defp resolve_targets(caster, %Cast{spell: %Spell{} = spell, targets: %Target{} = targets} = cast) do
    opts = [triggered?: cast.triggered?, cast_item_guid: cast.cast_item_guid, locations: cast.requirements.locations]

    if UnitTargets.required?(spell) or LocationTargets.required?(spell) or SharedDamage.required?(spell) do
      units = cast.requirements.units || %UnitTargets{}
      plan = TargetResolver.resolve_plan(caster, spell, targets, units, opts)
      {UnitTargets.guids(plan), plan}
    else
      {TargetResolver.resolve(caster, spell, targets, opts), nil}
    end
  end
end
