--[[
External Toughness recovery coverage

Tracked from client-visible recipient buffs or synchronized player state:
- Cryptic: Voltaic Restoration, Servo-skull Medicae, and upgraded Overload.
- Adamant: Nuncio-Aquila (base and improved) and Pinning-dog ally regeneration.
- Zealot: Bolstering Prayer.
- Psyker: force-field sphere regeneration.
- Veteran: Target Down.
- Broker: shared Durability stimm restoration and regeneration.

Not tracked because the client lacks a sufficiently specific authoritative signal:
- Cryptic Ally Coherency Defenses: no recipient marker or replicated source cooldown.
- Adamant Terminus Warrant support: remote stacks and their consumption are unavailable.
- Veteran improved medical crate: active job state and the improved-crate flag are unavailable.
- Broker Vulture's Mark recovery: remote maximum-stack state is unavailable.

Excluded several talents only defined in the game's source but not reachable to live players.
]]

local mod = get_mod("OverflowMeter")
local AttackSettings = require("scripts/settings/damage/attack_settings")
local TalentSettings = require("scripts/settings/talent/talent_settings")

local Recovery = mod._recovery
local Managers = Managers
local NetworkLookup = NetworkLookup
local ScriptUnit = ScriptUnit
local math_min = math.min
local pairs = pairs
local type = type

local FULL_TOUGHNESS_EPSILON = 0.999
local COMBAT_ABILITY_TYPE = "combat_ability"
local ATTACK_RESULT_DIED = AttackSettings.attack_results.died

local cryptic_settings = TalentSettings.cryptic or {}
local adamant_settings = TalentSettings.adamant or {}
local zealot_settings_3 = TalentSettings.zealot_3 or {}
local psyker_settings_3 = TalentSettings.psyker_3 or {}
local veteran_tag_settings = TalentSettings.veteran_tag or {}
local broker_stimm_settings = TalentSettings.broker_stimm or {}

local cryptic_ability_fraction = cryptic_settings.cryptic_coherency_toughness_on_ability
    and cryptic_settings.cryptic_coherency_toughness_on_ability.toughness_replenish_percent or 0.2
local overload_settings = cryptic_settings.overload or {}
local overload_fraction = overload_settings.toughness_percent_restored or 0.2
local prayer_settings = zealot_settings_3.bolstering_prayer or {}
local prayer_rate = prayer_settings.team_toughness or 0.25
local prayer_tick_fraction = prayer_settings.toughness_percentage or 0.2
local prayer_tick_rate = prayer_settings.tick_rate or 0.8
local veteran_tag_fraction_per_stack = 0.05
local veteran_tag_max_stacks = veteran_tag_settings.max_stacks_talent or veteran_tag_settings.max_stacks or 6
local broker_toughness_restore_settings = broker_stimm_settings.broker_stimm_durability_1 or {}
local broker_toughness_restore_fraction = broker_toughness_restore_settings.buff_data
    and broker_toughness_restore_settings.buff_data.buff_params
    and broker_toughness_restore_settings.buff_data.buff_params.toughness_amount or 0.0625
local broker_toughness_over_time_settings = broker_stimm_settings.broker_stimm_durability_5b or {}
local broker_toughness_over_time_fraction = broker_toughness_over_time_settings.buff_data
    and broker_toughness_over_time_settings.buff_data.buff_params
    and broker_toughness_over_time_settings.buff_data.buff_params.toughness_amount or 0.05

local drone_settings = adamant_settings.blitz_ability and adamant_settings.blitz_ability.drone or {}
local pinning_dog_settings = adamant_settings.pinning_dog_kills_buff_allies or {}
local psyker_sphere_settings = psyker_settings_3.combat_ability or {}
local medicae_settings = cryptic_settings.servo_skull_medicae or {}

-- These buffs are authoritative recipient-side evidence. Unlike server-only recovery
-- procs, their presence is replicated to the client that owns the tracked unit.
local CONTINUOUS_SOURCES = {
    cryptic_servo_skull_medicae_buff = {
        fraction = medicae_settings.toughness_percent or 0.2,
        reason = "medicae_skull",
    },
    adamant_drone_base_buff = {
        fraction = drone_settings.toughness or 0.05,
        reason = "adamant_buff_drone",
    },
    adamant_drone_improved_buff = {
        fraction = drone_settings.toughness_improved or 0.075,
        reason = "adamant_buff_drone",
    },
    adamant_pinning_dog_kills_buff_allies_buff = {
        fraction = (pinning_dog_settings.toughness or 0.1) / (pinning_dog_settings.duration or 5),
        reason = "pinning_dog_kills_buff_allies",
    },
    psyker_boost_allies_in_sphere_buff = {
        fraction = psyker_sphere_settings.toughness_for_allies or 0.1,
        reason = "psyker_sphere",
    },
    broker_syringe_toughness_over_time = {
        fraction = broker_toughness_over_time_fraction,
        reason = "broker_syringe",
        stack_instances = true,
    },
}

-- Discrete recipient buffs identify actual server-selected recovery targets without
-- reconstructing target selection from nearby players or generic combat events.
local MARKER_PULSES = {
    cryptic_overload_keystone_allies_buff = {
        fraction = overload_fraction,
        reason = "cryptic_talent",
        overload_upgrade = true,
    },
    broker_syringe_toughness_restore = {
        fraction = broker_toughness_restore_fraction,
        reason = "broker_syringe",
        add_only = true,
    },
}

local External = {
    unit = nil,
    buff_extension = nil,
    toughness_extension = nil,
    ctx = nil,
    last_full = false,
}

-- Units disappear between missions, so weak keys prevent observations from retaining
-- engine units if a teardown callback is missed.
local ability_states = setmetatable({}, { __mode = "k" })

-- Normal and ignore-stat-buff amounts must remain separate: Veteran's Target Down
-- deliberately bypasses the recipient's Toughness replenishment modifiers.
local pending = {
    full_fraction = 0,
    full_ignore_fraction = 0,
    full_flat = 0,
    full_ignore_flat = 0,
    group_fraction = 0,
    group_ignore_fraction = 0,
    group_flat = 0,
    group_ignore_flat = 0,
    group_full_fraction = 0,
    group_full_ignore_fraction = 0,
    group_full_flat = 0,
    group_full_ignore_flat = 0,
}

local result = {}

local function _clear_pending()
    for key in pairs(pending) do
        pending[key] = 0
    end
end

local function _clear_result()
    for key in pairs(pending) do
        result[key] = 0
    end

    result.continuous_fraction = 0
    result.continuous_group_fraction = 0
end

local function _reset_observations()
    for unit in pairs(ability_states) do
        ability_states[unit] = nil
    end

    _clear_pending()
    _clear_result()
end

local function _has_talent_buff(talent_extension, buff_template_name)
    if not talent_extension or not talent_extension.buff_template_tier then
        return false
    end

    local tier = talent_extension:buff_template_tier(buff_template_name)

    return tier ~= nil and tier ~= 0
end

local function _has_special_rule(talent_extension, rule_name)
    return talent_extension
        and talent_extension.has_special_rule
        and talent_extension:has_special_rule(rule_name)
        and true
        or false
end

local function _live_owner_extension(system_name)
    local unit = External.unit
    local alive_units = ALIVE

    if not unit or not alive_units or not alive_units[unit] then
        return nil
    end

    return ScriptUnit.has_extension(unit, system_name)
end

local function _refresh_recovery_context()
    local ctx = External.ctx
    local buff_extension = _live_owner_extension("buff_system")

    if not ctx or not buff_extension then
        return nil
    end

    External.buff_extension = buff_extension
    ctx.buff_extension = buff_extension

    return ctx
end

local function _currently_full()
    local toughness_extension = _live_owner_extension("toughness_system")

    External.toughness_extension = toughness_extension

    return toughness_extension
        and toughness_extension:current_toughness_percent() >= FULL_TOUGHNESS_EPSILON
        or false
end

local function _queue_percentage(fraction, ignore_stat_buffs, reason, is_group_source)
    local ctx = _refresh_recovery_context()

    if not ctx or not fraction or fraction <= 0 or not Recovery.is_allowed(ctx, reason) then
        return
    end

    -- A replicated signal commonly arrives after the server already attempted recovery.
    -- Requiring full Toughness both before and after prevents a partial-to-full recovery
    -- from being mistaken for a Power Overflow proc.
    local was_full = External.last_full and _currently_full()

    if was_full then
        local key = ignore_stat_buffs and "full_ignore_fraction" or "full_fraction"

        pending[key] = pending[key] + fraction
    end

    if is_group_source then
        local group_key = ignore_stat_buffs and "group_ignore_fraction" or "group_fraction"

        pending[group_key] = pending[group_key] + fraction

        if was_full then
            local group_full_key = ignore_stat_buffs and "group_full_ignore_fraction" or "group_full_fraction"

            pending[group_full_key] = pending[group_full_key] + fraction
        end
    end
end

local function _players()
    local player_manager = Managers.player

    return player_manager and player_manager.players and player_manager:players()
end

local function _in_owner_coherency(unit)
    local owner_unit = External.unit
    local alive_units = ALIVE

    if unit == owner_unit then
        return owner_unit ~= nil and alive_units and alive_units[owner_unit] and true or false
    end

    if not owner_unit
        or not alive_units
        or not alive_units[owner_unit]
        or not unit
        or not alive_units[unit]
    then
        return false
    end

    local coherency_extension = ScriptUnit.has_extension(owner_unit, "coherency_system")
    local units = coherency_extension and coherency_extension:in_coherence_units()

    return units and units[unit] ~= nil or false
end

local function _talent_extension(unit)
    return unit and ScriptUnit.has_extension(unit, "talent_system")
end

local function _ability_extension(unit)
    return unit and ScriptUnit.has_extension(unit, "ability_system")
end

local function _equipped_combat_ability(ability_extension)
    if not ability_extension or not ability_extension.ability_is_equipped then
        return nil
    end

    return ability_extension:ability_is_equipped(COMBAT_ABILITY_TYPE)
end

local function _process_ability_use(unit, talent_extension)
    if not _in_owner_coherency(unit) then
        return
    end

    local is_group_source = unit ~= External.unit

    if _has_talent_buff(talent_extension, "cryptic_coherency_toughness_on_ability") then
        _queue_percentage(cryptic_ability_fraction, false, "cryptic_talent", is_group_source)
    end
end

local function _gameplay_time()
    local time_manager = Managers.time

    if time_manager and time_manager.has_timer and time_manager:has_timer("gameplay") then
        return time_manager:time("gameplay")
    end

    return 0
end

local function _process_prayer(unit, state, equipped_ability, continuous)
    local is_prayer = equipped_ability and equipped_ability.ability_group == "bolstering_prayer"

    if not is_prayer or not _in_owner_coherency(unit) then
        state.prayer_active = false

        return
    end

    -- Remote action objects do not run on this client, but the synchronized component
    -- exposes the prayer's active window. Local timing reproduces its periodic pulses.
    local unit_data_extension = ScriptUnit.has_extension(unit, "unit_data_system")
    local component = unit_data_extension
        and unit_data_extension.read_component
        and unit_data_extension:read_component("combat_ability")
    local active = component and component.active or false
    local now = _gameplay_time()

    if active and not state.prayer_active then
        state.prayer_started_at = now
        state.prayer_next_tick = now + prayer_tick_rate
    end

    state.prayer_active = active

    local ctx = _refresh_recovery_context()

    if not active or not ctx or not Recovery.is_allowed(ctx, "zealot_channel") then
        return
    end

    local first_phase = now < (state.prayer_started_at or now) + prayer_tick_rate
    local rate = prayer_rate * (first_phase and 1.75 or 1)

    continuous.fraction = continuous.fraction + rate

    if unit ~= External.unit then
        continuous.group_fraction = continuous.group_fraction + rate
    end

    local next_tick = state.prayer_next_tick or now + prayer_tick_rate

    while now >= next_tick do
        _queue_percentage(prayer_tick_fraction, false, "zealot_channel", unit ~= External.unit)

        next_tick = next_tick + prayer_tick_rate
    end

    state.prayer_next_tick = next_tick
end

local function _scan_player_states(continuous)
    local players = _players()

    if not players then
        return
    end

    for _, player in pairs(players) do
        local unit = player.player_unit
        local alive_units = ALIVE

        if unit and alive_units and alive_units[unit] then
            local ability_extension = _ability_extension(unit)
            local talent_extension = _talent_extension(unit)
            local equipped_ability = _equipped_combat_ability(ability_extension)
            local state = ability_states[unit]

            if not state then
                state = {}
                ability_states[unit] = state
            end

            -- Husk actions are not available locally. Charge transitions are synchronized
            -- for HUD cooldowns, making them the common client signal for peer ability use.
            if ability_extension and ability_extension.remaining_ability_charges then
                local charges = ability_extension:remaining_ability_charges(COMBAT_ABILITY_TYPE)
                local previous_charges = state.charges

                if previous_charges and charges < previous_charges then
                    _process_ability_use(unit, talent_extension)
                end

                state.charges = charges
            end

            _process_prayer(unit, state, equipped_ability, continuous)
        end
    end
end

local function _scan_continuous_buffs(continuous)
    local buff_extension = _live_owner_extension("buff_system")

    External.buff_extension = buff_extension

    if External.ctx then
        External.ctx.buff_extension = buff_extension
    end

    local buffs = buff_extension and buff_extension.buffs and buff_extension:buffs()

    if not buffs then
        return
    end

    local found = {}

    for i = 1, #buffs do
        local buff_instance = buffs[i]
        local template = buff_instance.template and buff_instance:template()
        local template_name = template and template.name
        local source = template_name and CONTINUOUS_SOURCES[template_name]

        if source
            and (source.stack_instances or not found[template_name])
            and Recovery.is_allowed(External.ctx, source.reason)
        then
            found[template_name] = true
            continuous.fraction = continuous.fraction + source.fraction
            continuous.group_fraction = continuous.group_fraction + source.fraction
        end
    end
end

local function _certain_overload_source()
    local players = _players()

    if not players then
        return false, false
    end

    local candidate_count = 0
    local owner_is_candidate = false

    for _, player in pairs(players) do
        local unit = player.player_unit
        local talent_extension = unit and _talent_extension(unit)

        if unit
            and _in_owner_coherency(unit)
            and _has_talent_buff(talent_extension, "cryptic_overload_keystone")
        then
            candidate_count = candidate_count + 1
            owner_is_candidate = owner_is_candidate or unit == External.unit

            -- The marker is applied by the base keystone, but recovery only happens
            -- with this upgrade. If any possible source lacks it, the RPC cannot tell
            -- us which Cryptic triggered and counting would create a false positive.
            if not _has_special_rule(
                talent_extension,
                "cryptic_overload_keystone_explosion_restores_toughness_and_stamina"
            ) then
                return false, false
            end
        end
    end

    if candidate_count == 0 then
        return false, false
    end

    -- If the tracked Cryptic is one of several candidates, total recovery is certain
    -- but attribution to an ally is not.
    return true, not owner_is_candidate
end

local function _queue_marker(template_name, is_start_time_refresh)
    local pulse = template_name and MARKER_PULSES[template_name]

    if not pulse or is_start_time_refresh and pulse.add_only then
        return
    end

    local is_group_source = true

    if pulse.overload_upgrade then
        local certain

        certain, is_group_source = _certain_overload_source()

        if not certain then
            return
        end
    end

    _queue_percentage(pulse.fraction, false, pulse.reason, is_group_source)
end

External.sample = function (ctx, is_full)
    local unit = ctx.unit
    local alive_units = ALIVE
    local alive = unit and alive_units and alive_units[unit]
    local buff_extension = alive and ScriptUnit.has_extension(unit, "buff_system")
    local toughness_extension = alive and ScriptUnit.has_extension(unit, "toughness_system")

    if not buff_extension or not toughness_extension then
        External.unit = nil
        External.buff_extension = nil
        External.toughness_extension = nil
        External.ctx = nil
        External.last_full = false

        _reset_observations()

        return result
    end

    ctx.buff_extension = buff_extension
    ctx.toughness_extension = toughness_extension

    if unit ~= External.unit
        or buff_extension ~= External.buff_extension
        or toughness_extension ~= External.toughness_extension
    then
        External.unit = unit
        External.buff_extension = buff_extension
        External.toughness_extension = toughness_extension
        External.ctx = ctx
        External.last_full = is_full

        _reset_observations()
    else
        External.ctx = ctx
    end

    local continuous = {
        fraction = 0,
        group_fraction = 0,
    }

    _scan_continuous_buffs(continuous)
    _scan_player_states(continuous)

    for key, value in pairs(pending) do
        result[key] = value
    end

    result.continuous_fraction = continuous.fraction
    result.continuous_group_fraction = continuous.group_fraction

    _clear_pending()

    External.last_full = is_full

    return result
end

local function _is_current_buff_extension(buff_extension)
    local current_extension = _live_owner_extension("buff_system")

    if not current_extension or buff_extension ~= current_extension then
        return false
    end

    External.buff_extension = current_extension

    if External.ctx then
        External.ctx.buff_extension = current_extension
    end

    return true
end

External.on_buff_added = function (buff_extension, buff_template_id)
    if not _is_current_buff_extension(buff_extension) then
        return
    end

    local template_name = NetworkLookup.buff_templates[buff_template_id]

    _queue_marker(template_name, false)
end

External.on_buff_start_time = function (buff_extension, server_index)
    if not _is_current_buff_extension(buff_extension) then
        return
    end

    -- Max-stack refreshes do not add a second buff; the server only resynchronizes the
    -- existing start time. Treating that RPC as another marker preserves repeat procs.
    local local_index = buff_extension._buff_index_map and buff_extension._buff_index_map[server_index]
    local buff_instance = local_index and buff_extension._buffs_by_index and buff_extension._buffs_by_index[local_index]
    local template_name = buff_instance and buff_instance.template_name and buff_instance:template_name()

    _queue_marker(template_name, true)
end

local function _smart_tag(attacked_unit)
    local state_managers = Managers.state
    local extension_manager = state_managers and state_managers.extension
    local smart_tag_system = extension_manager and extension_manager.system and extension_manager:system("smart_tag_system")

    return smart_tag_system
        and smart_tag_system.unit_tag
        and smart_tag_system:unit_tag(attacked_unit)
        or nil
end

local function _tagger_unit(tag)
    if not tag then
        return nil
    end

    if type(tag.tagger_unit) == "function" then
        return tag:tagger_unit()
    end

    return tag.tagger_unit
end

External.on_attack_result = function (attacked_unit, attack_result)
    local alive_units = ALIVE

    if not External.unit
        or not alive_units
        or not alive_units[External.unit]
        or attack_result ~= ATTACK_RESULT_DIED
        or not attacked_unit
    then
        return
    end

    local tagger_unit = _tagger_unit(_smart_tag(attacked_unit))

    if not tagger_unit or tagger_unit == External.unit or not _in_owner_coherency(tagger_unit) then
        return
    end

    local talent_extension = _talent_extension(tagger_unit)

    if not _has_special_rule(talent_extension, "veteran_improved_tag_dead_bonus") then
        return
    end

    -- The synchronized talent resource is the stack count the server applied to the
    -- tagged target. This also matches the existing local Veteran estimator.
    local unit_data_extension = ScriptUnit.has_extension(tagger_unit, "unit_data_system")
    local resource = unit_data_extension
        and unit_data_extension.read_component
        and unit_data_extension:read_component("talent_resource")
    local stacks = math_min(resource and resource.current_resource or 0, veteran_tag_max_stacks)

    if stacks > 0 then
        _queue_percentage(veteran_tag_fraction_per_stack * stacks, true, "veteran_tag", true)
    end
end

External.disable = function ()
    External.unit = nil
    External.buff_extension = nil
    External.toughness_extension = nil
    External.ctx = nil
    External.last_full = false

    _reset_observations()
end

return External
