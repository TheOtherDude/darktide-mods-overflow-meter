--[[
External Toughness recovery coverage

Tracked from client-visible recipient buffs or synchronized player state:
- Cryptic: Voltaic Restoration, Servo-skull Medicae, and upgraded Overload.
- Adamant: Nuncio-Aquila (base and improved) and Pinning-dog ally regeneration.
- Zealot: Bolstering Prayer.
- Psyker: force-field sphere regeneration.
- Veteran: Target Down.
- Broker: shared Durability stimm restoration and regeneration.
- Dauntless: Toughness Share (1s sustained-full-bar ally tick) and Radiance
  burning/holy kill ally recovery (2.5%). Dauntless's +20% Toughness replenishment
  coherency aura is already reflected automatically via stat_buffs.

Not tracked because the client lacks a sufficiently specific authoritative signal
or because full-bar recovery does not occur:
- Cryptic Ally Coherency Defenses: no recipient marker or replicated source cooldown.
- Adamant Terminus Warrant support: remote stacks and their consumption are unavailable.
- Veteran improved medical crate: active job state and the improved-crate flag are unavailable.
- Broker Vulture's Mark recovery: remote maximum-stack state is unavailable.
- Dauntless Icon of Purity Banner: at >= 100% Toughness the server grants golden
  toughness_bonus_flat without calling Toughness.replenish_flat (0 overflow procs);
  below 100%, always-share bar_gain captures recovered fill (minor crossing-tick excess
  is accepted for v1).

Excluded several talents only defined in the game's source but not reachable to live players.
]]

local mod = get_mod("OverflowMeter")
local AttackSettings = require("scripts/settings/damage/attack_settings")
local TalentSettings = require("scripts/settings/talent/talent_settings")

local Recovery = mod._recovery
local Managers = Managers
local NetworkLookup = NetworkLookup
local ScriptUnit = ScriptUnit
local math_abs = math.abs
local math_max = math.max
local math_min = math.min
local pairs = pairs
local type = type

local FULL_TOUGHNESS_EPSILON = 0.999
local COMBAT_ABILITY_TYPE = "combat_ability"
local ATTACK_RESULT_DIED = AttackSettings.attack_results.died
local ATTACK_TYPE_MELEE = AttackSettings.attack_types and AttackSettings.attack_types.melee or "melee"
local ATTACK_TYPE_RANGED = AttackSettings.attack_types and AttackSettings.attack_types.ranged or "ranged"
local ATTACK_TYPE_BUFF = AttackSettings.attack_types and AttackSettings.attack_types.buff or "buff"
local RECENTLY_AFFLICTED_TTL = 1.0

local cryptic_settings = TalentSettings.cryptic or {}
local adamant_settings = TalentSettings.adamant or {}
local zealot_settings_3 = TalentSettings.zealot_3 or {}
local psyker_settings_3 = TalentSettings.psyker_3 or {}
local veteran_tag_settings = TalentSettings.veteran_tag or {}
local broker_stimm_settings = TalentSettings.broker_stimm or {}
local dauntless_settings = TalentSettings.dauntless or {}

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

local dauntless_share_settings = dauntless_settings.dauntless_passive_toughness_share or {}
local dauntless_share_interval = dauntless_share_settings.interval or 1
local dauntless_share_ally_fraction_per_ally = (dauntless_share_settings.toughness or 0.01) * (dauntless_share_settings.ally_share or 0.5)
local dauntless_radiance_settings = dauntless_settings.keystones
    and dauntless_settings.keystones.radiance
    and dauntless_settings.keystones.radiance.stamina_toughness_on_kill or {}
local dauntless_radiance_ally_fraction = dauntless_radiance_settings.toughness_regen_allies or 0.025

local drone_settings = adamant_settings.blitz_ability and adamant_settings.blitz_ability.drone or {}
local pinning_dog_settings = adamant_settings.pinning_dog_kills_buff_allies or {}
local psyker_sphere_settings = psyker_settings_3.combat_ability or {}
local medicae_settings = cryptic_settings.servo_skull_medicae or {}

local PEER_SHARER_BUFF_NAMES = {
    "cryptic_shared_toughness",
    "veteran_share_toughness_gained",
    "dauntless_passive_toughness_sharing",
}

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
        source = "cryptic_overload",
    },
    broker_syringe_toughness_restore = {
        fraction = broker_toughness_restore_fraction,
        reason = "broker_syringe",
        add_only = true,
        source = "broker_syringe_restore",
    },
}

local function _new_radiance_bucket()
    return {
        live_stacks = 0,
        cache_only_stacks = 0,
        missing_target = 0,
        stripped_same_t = 0,
        total_afflicted = 0,
    }
end

local function _new_radiance_role_diag()
    return {
        direct = _new_radiance_bucket(),
        buff = _new_radiance_bucket(),
        other = _new_radiance_bucket(),
    }
end

local External = {
    unit = nil,
    buff_extension = nil,
    toughness_extension = nil,
    ctx = nil,
    last_full = false,
    _prev_frame_full = false,
    sustained_full = false,
    _any_radiance_kill_active = false,
    _has_peer_sharer_in_coherency = false,
    _diag = {
        radiance_unknown_kills = 0,
        radiance = {
            owner = _new_radiance_role_diag(),
            ally = _new_radiance_role_diag(),
        },
    },
}

-- Units disappear between missions, so weak keys prevent observations from retaining
-- engine units if a teardown callback is missed.
local ability_states = setmetatable({}, { __mode = "k" })
local recently_afflicted = setmetatable({}, { __mode = "k" })
local radiance_update_records = setmetatable({}, { __mode = "k" })
local radiance_update_seq = 0
local radiance_summary_logged = false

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

local pending_discrete_events = {}

local result = {
    discrete_events = {},
}

local scratch_found = {}
local scratch_frame_continuous = {
    fraction = 0,
    group_fraction = 0,
}

local function _clear_array(t)
    for i = #t, 1, -1 do
        t[i] = nil
    end
end

local function _clear_map(t)
    for k in pairs(t) do
        t[k] = nil
    end
end

local function _clear_pending()
    for key in pairs(pending) do
        pending[key] = 0
    end

    _clear_array(pending_discrete_events)
end

local function _clear_result()
    for key in pairs(pending) do
        result[key] = 0
    end

    result.continuous_fraction = 0
    result.continuous_group_fraction = 0
    _clear_array(result.discrete_events)
end

local function _reset_observations()
    for unit in pairs(ability_states) do
        ability_states[unit] = nil
    end

    for unit in pairs(recently_afflicted) do
        recently_afflicted[unit] = nil
    end

    for unit in pairs(radiance_update_records) do
        radiance_update_records[unit] = nil
    end

    External._any_radiance_kill_active = false
    External._has_peer_sharer_in_coherency = false

    _clear_pending()
    _clear_result()
end

local function _gameplay_time()
    local time_manager = Managers.time

    if time_manager and time_manager.has_timer and time_manager:has_timer("gameplay") then
        return time_manager:time("gameplay")
    end

    return 0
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

    if not ctx or not buff_extension or buff_extension ~= External.buff_extension then
        return nil
    end

    return ctx
end

local function _currently_full()
    local toughness_extension = _live_owner_extension("toughness_system")

    return toughness_extension
        and toughness_extension:current_toughness_percent() >= FULL_TOUGHNESS_EPSILON
        or false
end

local function _snapshot_percentage_points(fraction, ignore_stat_buffs)
    local toughness_extension = _live_owner_extension("toughness_system") or External.toughness_extension

    if not toughness_extension then
        return 0
    end

    local points = fraction * toughness_extension:max_toughness()

    if not ignore_stat_buffs then
        local buff_extension = External.buff_extension
        local stat_buffs = buff_extension and buff_extension.stat_buffs and buff_extension:stat_buffs()

        if stat_buffs then
            points = points * (stat_buffs.toughness_replenish_modifier or 1) * (stat_buffs.toughness_replenish_multiplier or 1)
        end
    end

    return points
end

local function _count_owner_coherency_allies()
    local owner_unit = External.unit
    local alive_units = ALIVE

    if not owner_unit or not alive_units or not alive_units[owner_unit] then
        return 0
    end

    local coherency_extension = ScriptUnit.has_extension(owner_unit, "coherency_system")
    local units = coherency_extension and coherency_extension:in_coherence_units()

    if not units then
        return 0
    end

    local allies = 0

    for coherency_unit in pairs(units) do
        if coherency_unit ~= owner_unit and alive_units[coherency_unit] and ScriptUnit.has_extension(coherency_unit, "toughness_system") then
            allies = allies + 1
        end
    end

    return allies
end

local function _queue_percentage(fraction, ignore_stat_buffs, reason, is_group_source, source_tag, only_when_full)
    local ctx = _refresh_recovery_context()

    if not ctx or not fraction or fraction <= 0 or not Recovery.is_allowed(ctx, reason) then
        return
    end

    -- A replicated signal commonly arrives after the server already attempted recovery.
    -- Requiring full Toughness both before and after prevents a partial-to-full recovery
    -- from being mistaken for a Power Overflow proc. For unsynchronized remote interval
    -- buffs (only_when_full), also require no observed intra-sample deficit (sustained_full).
    local was_full = External.last_full and External._prev_frame_full and _currently_full()

    if only_when_full then
        if not External.sustained_full or not was_full then
            return
        end
    end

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

    local points = _snapshot_percentage_points(fraction, ignore_stat_buffs)

    if points > 0 then
        local toughness_extension = _live_owner_extension("toughness_system") or External.toughness_extension
        local deficit = toughness_extension and toughness_extension:toughness_damage() or nil
        local is_full = toughness_extension and (toughness_extension:current_toughness_percent() >= FULL_TOUGHNESS_EPSILON) or nil
        local max_toughness = toughness_extension and toughness_extension:max_toughness() or nil

        pending_discrete_events[#pending_discrete_events + 1] = {
            points = points,
            t = _gameplay_time(),
            source = source_tag or reason or "external",
            allies = _count_owner_coherency_allies(),
            deficit = deficit,
            is_full = is_full,
            bar_epoch = mod._bar_epoch,
            max_epoch = mod._max_epoch,
            max_toughness = max_toughness,
        }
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
        _queue_percentage(cryptic_ability_fraction, false, "cryptic_talent", is_group_source, "cryptic_voltaic_restoration", false)
    end
end

local function _update_ability_charges(unit, state, talent_extension, ability_extension)
    -- Husk actions are not available locally. Charge transitions are synchronized
    -- for HUD cooldowns, making them the common client signal for peer ability use.
    if ability_extension and ability_extension.remaining_ability_charges then
        local charges = ability_extension:remaining_ability_charges(COMBAT_ABILITY_TYPE)
        local previous_charges = state.charges

        if previous_charges ~= nil and charges < previous_charges then
            _process_ability_use(unit, talent_extension)
        end

        state.charges = charges
    end
end

-- Tracks the Zealot Bolstering Prayer channel timeline independently of recipient
-- coherency so joining an ongoing channel never replays the opening pulse.
-- Server ActionZealotChannel starts with _next_tick_t = t, _num_ticks = 0:
--   - First fixed_update: 1.75x continuous rate, immediate 20% pulse, _num_ticks -> 1, _next_tick_t += 0.8s
--   - Subsequent fixed_updates: 1.0x continuous rate (0.25/s), 20% pulse every 0.8s
local function _update_prayer_state(unit, state, equipped_ability, continuous)
    local is_prayer = equipped_ability and equipped_ability.ability_group == "bolstering_prayer"

    if not is_prayer then
        state.prayer_active = false
        state.prayer_next_tick = nil
        state.prayer_boost_frame_t = nil

        return
    end

    local unit_data_extension = ScriptUnit.has_extension(unit, "unit_data_system")
    local component = unit_data_extension
        and unit_data_extension.read_component
        and unit_data_extension:read_component("combat_ability")
    local active = component and component.active and true or false
    local now = _gameplay_time()
    local prev_active = state.prayer_active

    if not active then
        state.prayer_active = false
        state.prayer_next_tick = nil
        state.prayer_boost_frame_t = nil

        return
    end

    local in_coherency = _in_owner_coherency(unit)
    local is_group_source = unit ~= External.unit
    local ctx = _refresh_recovery_context()
    local allowed = in_coherency and ctx ~= nil and Recovery.is_allowed(ctx, "zealot_channel")

    if prev_active == false then
        state.prayer_active = true
        state.prayer_next_tick = now + prayer_tick_rate
        state.prayer_boost_frame_t = now

        if allowed then
            _queue_percentage(prayer_tick_fraction, false, "zealot_channel", is_group_source, "zealot_prayer_tick", false)
        end
    elseif prev_active == nil then
        state.prayer_active = true
        state.prayer_next_tick = now + prayer_tick_rate
        state.prayer_boost_frame_t = nil
    else
        local next_tick = state.prayer_next_tick or now + prayer_tick_rate

        while now >= next_tick do
            if allowed then
                _queue_percentage(prayer_tick_fraction, false, "zealot_channel", is_group_source, "zealot_prayer_tick", false)
            end

            next_tick = next_tick + prayer_tick_rate
        end

        state.prayer_next_tick = next_tick
    end

    if continuous and allowed then
        local boosted = state.prayer_boost_frame_t ~= nil and now == state.prayer_boost_frame_t
        local rate = prayer_rate * (boosted and 1.75 or 1)

        continuous.fraction = continuous.fraction + rate

        if is_group_source then
            continuous.group_fraction = continuous.group_fraction + rate
        end
    end
end

-- Tracks remote Sister's dauntless_passive_toughness_share (1s interval buff).
-- Explicitly excludes the local owner unit (handled by OverflowMeter_pulses_dauntless).
-- Keeps the 1s cadence advancing across coherency exits without paying missed ticks,
-- and gates emission on sustained full bar (only_when_full = true) so below-full
-- ticks observed via bar_gain are never double-counted under unknown phase offset.
local function _process_dauntless_toughness_share(unit, state, talent_extension)
    if unit == External.unit or not _has_talent_buff(talent_extension, "dauntless_passive_toughness_share") then
        state.dauntless_share_next_tick = nil

        return
    end

    local now = _gameplay_time()
    local next_tick = state.dauntless_share_next_tick

    if not next_tick then
        state.dauntless_share_next_tick = now + dauntless_share_interval

        return
    end

    if now < next_tick then
        return
    end

    local ticks_crossed = 0

    while now >= next_tick do
        next_tick = next_tick + dauntless_share_interval
        ticks_crossed = ticks_crossed + 1
    end

    state.dauntless_share_next_tick = next_tick

    if not _in_owner_coherency(unit) then
        return
    end

    local ally_coherency = ScriptUnit.has_extension(unit, "coherency_system")
    local num_units = ally_coherency and ally_coherency.num_units_in_coherency and ally_coherency:num_units_in_coherency() or 0
    local num_others = math_max(num_units - 1, 0)

    if num_others <= 0 then
        return
    end

    -- Emit at most one tick per crossed interval on sustained full bar.
    for _ = 1, ticks_crossed do
        _queue_percentage(
            dauntless_share_ally_fraction_per_ally * num_others,
            false,
            "dauntless_talent",
            true,
            "dauntless_ally_toughness_share",
            true
        )
    end
end

local function _has_any_sharer_talent(talent_extension)
    if not talent_extension then
        return false
    end

    for i = 1, #PEER_SHARER_BUFF_NAMES do
        if _has_talent_buff(talent_extension, PEER_SHARER_BUFF_NAMES[i]) then
            return true
        end
    end

    return false
end

local function _scan_player_states(continuous)
    local players = _players()

    External._any_radiance_kill_active = false
    External._has_peer_sharer_in_coherency = false

    if not players then
        return
    end

    local alive_units = ALIVE

    for _, player in pairs(players) do
        local unit = player.player_unit

        if unit and alive_units and alive_units[unit] then
            local ability_extension = _ability_extension(unit)
            local talent_extension = _talent_extension(unit)
            local equipped_ability = _equipped_combat_ability(ability_extension)
            local state = ability_states[unit]

            if not state then
                state = {}
                ability_states[unit] = state
            end

            if _has_talent_buff(talent_extension, "dauntless_keystone_radiance_stamina_toughness_on_kill") then
                External._any_radiance_kill_active = true
            end

            if unit ~= External.unit and _in_owner_coherency(unit) and _has_any_sharer_talent(talent_extension) then
                External._has_peer_sharer_in_coherency = true
            end

            _update_ability_charges(unit, state, talent_extension, ability_extension)
            _update_prayer_state(unit, state, equipped_ability, continuous)
            _process_dauntless_toughness_share(unit, state, talent_extension)
        end
    end
end

local function _scan_continuous_buffs(continuous, buff_extension, check_ctx)
    local ext = buff_extension or _live_owner_extension("buff_system")

    if not ext or ext ~= External.buff_extension then
        return
    end

    local buffs = ext.buffs and ext:buffs()

    if not buffs then
        return
    end

    local ctx = check_ctx or External.ctx

    _clear_map(scratch_found)

    for i = 1, #buffs do
        local buff_instance = buffs[i]
        local template = buff_instance.template and buff_instance:template()
        local template_name = template and template.name
        local source = template_name and CONTINUOUS_SOURCES[template_name]

        if source
            and (source.stack_instances or not scratch_found[template_name])
            and Recovery.is_allowed(ctx, source.reason)
        then
            scratch_found[template_name] = true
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

    _queue_percentage(pulse.fraction, false, pulse.reason, is_group_source, pulse.source, false)
end

External.active_continuous_fraction = function (ctx)
    local unit = ctx and ctx.unit or External.unit
    local alive_units = ALIVE

    if not unit or not alive_units or not alive_units[unit] then
        return 0
    end

    local buff_extension = ScriptUnit.has_extension(unit, "buff_system")

    if not buff_extension then
        return 0
    end

    local check_ctx = ctx or External.ctx
    local total = 0
    local buffs = buff_extension.buffs and buff_extension:buffs()

    if buffs then
        _clear_map(scratch_found)

        for i = 1, #buffs do
            local buff_instance = buffs[i]
            local template = buff_instance.template and buff_instance:template()
            local template_name = template and template.name
            local source = template_name and CONTINUOUS_SOURCES[template_name]

            if source
                and (source.stack_instances or not scratch_found[template_name])
                and Recovery.is_allowed(check_ctx, source.reason)
            then
                scratch_found[template_name] = true
                total = total + source.fraction
            end
        end
    end

    local players = _players()

    if players and Recovery.is_allowed(check_ctx, "zealot_channel") then
        local now = _gameplay_time()
        local coherency_extension = ScriptUnit.has_extension(unit, "coherency_system")
        local units_in_coherency = coherency_extension and coherency_extension:in_coherence_units()

        for _, player in pairs(players) do
            local p_unit = player.player_unit

            if p_unit and alive_units[p_unit] and (p_unit == unit or (units_in_coherency and units_in_coherency[p_unit])) then
                local equipped_ability = _equipped_combat_ability(_ability_extension(p_unit))

                if equipped_ability and equipped_ability.ability_group == "bolstering_prayer" then
                    local unit_data_extension = ScriptUnit.has_extension(p_unit, "unit_data_system")
                    local component = unit_data_extension
                        and unit_data_extension.read_component
                        and unit_data_extension:read_component("combat_ability")

                    if component and component.active then
                        local state = ability_states[p_unit]
                        local boosted = state ~= nil and state.prayer_boost_frame_t ~= nil and now == state.prayer_boost_frame_t

                        total = total + prayer_rate * (boosted and 1.75 or 1)
                    end
                end
            end
        end
    end

    return total
end

-- Per-frame transition observer for peer ability charge drops (Voltaic Restoration)
-- and Bolstering Prayer channel onset/ticks so pulses are timestamped on the exact
-- frame they become visible on the client rather than delayed to the 4 Hz sample.
-- When compute_continuous is true, also returns the active external continuous
-- recovery fraction from the same single player/buff pass (zero extra allocations).
External.observe_frame = function (ctx, compute_continuous)
    local unit = ctx and ctx.unit
    local alive_units = ALIVE
    local alive = unit and alive_units and alive_units[unit]
    local buff_extension = alive and ScriptUnit.has_extension(unit, "buff_system")
    local toughness_extension = alive and ScriptUnit.has_extension(unit, "toughness_system")

    if not buff_extension or not toughness_extension then
        return 0
    end

    local curr_full = toughness_extension:current_toughness_percent() >= FULL_TOUGHNESS_EPSILON

    if unit ~= External.unit
        or buff_extension ~= External.buff_extension
        or toughness_extension ~= External.toughness_extension
    then
        External.unit = unit
        External.buff_extension = buff_extension
        External.toughness_extension = toughness_extension
        External.ctx = ctx
        External.last_full = curr_full
        External._prev_frame_full = curr_full
        External.sustained_full = curr_full

        _reset_observations()
    else
        External.ctx = ctx
    end

    local continuous = nil

    if compute_continuous then
        scratch_frame_continuous.fraction = 0
        scratch_frame_continuous.group_fraction = 0
        continuous = scratch_frame_continuous

        _scan_continuous_buffs(continuous, buff_extension, ctx)
    end

    local players = _players()

    if players then
        for _, player in pairs(players) do
            local p_unit = player.player_unit

            if p_unit and alive_units[p_unit] then
                local ability_extension = _ability_extension(p_unit)
                local talent_extension = _talent_extension(p_unit)
                local equipped_ability = _equipped_combat_ability(ability_extension)
                local state = ability_states[p_unit]

                if not state then
                    state = {}
                    ability_states[p_unit] = state
                end

                _update_ability_charges(p_unit, state, talent_extension, ability_extension)
                _update_prayer_state(p_unit, state, equipped_ability, continuous)
            end
        end
    end

    External._prev_frame_full = curr_full

    return continuous and continuous.fraction or 0
end

External.sample = function (ctx, is_full, sustained_full)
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
        External._prev_frame_full = false
        External.sustained_full = false

        _reset_observations()

        return result
    end

    if unit ~= External.unit
        or buff_extension ~= External.buff_extension
        or toughness_extension ~= External.toughness_extension
    then
        External.unit = unit
        External.buff_extension = buff_extension
        External.toughness_extension = toughness_extension
        External.ctx = ctx
        External.last_full = is_full
        External._prev_frame_full = is_full

        if sustained_full ~= nil then
            External.sustained_full = sustained_full
        else
            External.sustained_full = is_full
        end

        _reset_observations()
    else
        External.ctx = ctx

        if sustained_full ~= nil then
            External.sustained_full = sustained_full
        else
            External.sustained_full = External.last_full and is_full
        end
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

    local out_events = result.discrete_events

    _clear_array(out_events)

    for i = 1, #pending_discrete_events do
        out_events[i] = pending_discrete_events[i]
    end

    result.continuous_fraction = continuous.fraction
    result.continuous_group_fraction = continuous.group_fraction

    _clear_pending()

    External.last_full = is_full
    External._prev_frame_full = is_full

    return result
end

local function _is_current_buff_extension(buff_extension)
    local current_extension = _live_owner_extension("buff_system")

    if not current_extension or buff_extension ~= current_extension or current_extension ~= External.buff_extension then
        return false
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

local function _is_same_radiance_update(record, now)
    return record ~= nil
        and record.update_seq == radiance_update_seq
        and math_abs(now - record.t) <= 1e-05
end

-- Called immediately before BuffExtensionBase.set_unit_local strips non-keep_on_death
-- buffs (such as holy and flamer_assault) from a dying minion on clients.
External.on_minion_set_unit_local = function (buff_extension)
    if not External._any_radiance_kill_active or not buff_extension or not buff_extension.current_stacks then
        return
    end

    local unit = buff_extension._unit

    if not unit then
        return
    end

    if (buff_extension:current_stacks("holy") or 0) > 0
        or (buff_extension:current_stacks("flamer_assault") or 0) > 0
    then
        local now = _gameplay_time()

        recently_afflicted[unit] = now + RECENTLY_AFFLICTED_TTL

        local rec = radiance_update_records[unit]

        if _is_same_radiance_update(rec, now) then
            rec.stripped = true

            if rec.reported and not rec.matched and rec.bucket then
                rec.bucket.stripped_same_t = rec.bucket.stripped_same_t + 1
                rec.matched = true
            end
        else
            radiance_update_records[unit] = {
                update_seq = radiance_update_seq,
                t = now,
                reported = false,
                stripped = true,
                matched = false,
                bucket = nil,
            }
        end
    end
end

External.on_update = function ()
    radiance_update_seq = radiance_update_seq + 1

    _clear_map(radiance_update_records)
end

local function _reset_radiance_bucket(bucket)
    bucket.live_stacks = 0
    bucket.cache_only_stacks = 0
    bucket.missing_target = 0
    bucket.stripped_same_t = 0
    bucket.total_afflicted = 0
end

External.reset_diagnostics = function ()
    External._diag.radiance_unknown_kills = 0
    radiance_summary_logged = false

    local radiance = External._diag.radiance

    for _, role_diag in pairs(radiance) do
        for _, bucket in pairs(role_diag) do
            _reset_radiance_bucket(bucket)
        end
    end

    _clear_map(radiance_update_records)
end

External.log_radiance_summary = function ()
    if radiance_summary_logged then
        return
    end

    local radiance = External._diag.radiance
    local owner = radiance.owner
    local ally = radiance.ally
    local total = owner.direct.total_afflicted + owner.direct.missing_target
        + owner.buff.total_afflicted + owner.buff.missing_target
        + owner.other.total_afflicted + owner.other.missing_target
        + ally.direct.total_afflicted + ally.direct.missing_target
        + ally.buff.total_afflicted + ally.buff.missing_target
        + ally.other.total_afflicted + ally.other.missing_target

    if total <= 0 then
        return
    end

    radiance_summary_logged = true

    mod:info(
        "Radiance Aura diagnostics | owner direct(tot=%d live=%d cache=%d same_u=%d miss=%d) buff(tot=%d live=%d cache=%d same_u=%d miss=%d) other(tot=%d live=%d cache=%d same_u=%d miss=%d) | ally direct(tot=%d live=%d cache=%d same_u=%d miss=%d) buff(tot=%d live=%d cache=%d same_u=%d miss=%d) other(tot=%d live=%d cache=%d same_u=%d miss=%d)",
        owner.direct.total_afflicted, owner.direct.live_stacks, owner.direct.cache_only_stacks, owner.direct.stripped_same_t, owner.direct.missing_target,
        owner.buff.total_afflicted, owner.buff.live_stacks, owner.buff.cache_only_stacks, owner.buff.stripped_same_t, owner.buff.missing_target,
        owner.other.total_afflicted, owner.other.live_stacks, owner.other.cache_only_stacks, owner.other.stripped_same_t, owner.other.missing_target,
        ally.direct.total_afflicted, ally.direct.live_stacks, ally.direct.cache_only_stacks, ally.direct.stripped_same_t, ally.direct.missing_target,
        ally.buff.total_afflicted, ally.buff.live_stacks, ally.buff.cache_only_stacks, ally.buff.stripped_same_t, ally.buff.missing_target,
        ally.other.total_afflicted, ally.other.live_stacks, ally.other.cache_only_stacks, ally.other.stripped_same_t, ally.other.missing_target
    )
end

External.was_recently_holy_or_burning = function (unit)
    local expires_at = unit and recently_afflicted[unit]

    return expires_at ~= nil and _gameplay_time() <= expires_at
end

External.has_peer_sharer = function ()
    return External._has_peer_sharer_in_coherency
end

External.diagnostics = function ()
    return External._diag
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

local function _process_veteran_target_down(attacked_unit)
    if not attacked_unit then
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
        _queue_percentage(veteran_tag_fraction_per_stack * stacks, true, "veteran_tag", true, "veteran_ally_target_down", false)
    end
end

local function _classify_radiance_kill_kind(attack_type, damage_profile)
    if attack_type == ATTACK_TYPE_BUFF then
        return "buff"
    end

    if attack_type == ATTACK_TYPE_MELEE
        or attack_type == ATTACK_TYPE_RANGED
        or (damage_profile ~= nil and damage_profile.count_as_ranged_attack)
    then
        return "direct"
    end

    return "other"
end

-- Non-mutating shared Revitalising Aura observer for owner and ally kills.
-- Records whether live stacks survived, whether the set_unit_local cache was needed,
-- and whether stripping occurred at the same gameplay timestamp, split by direct vs buff kills.
External.observe_radiance_kill = function (role, attacked_unit, attack_type, damage_profile)
    local role_diag = External._diag.radiance[role]
    local kind = _classify_radiance_kill_kind(attack_type, damage_profile)
    local bucket = role_diag and role_diag[kind]

    if not attacked_unit then
        if bucket then
            bucket.missing_target = bucket.missing_target + 1
        end

        return false
    end

    local enemy_buff_extension = ScriptUnit.has_extension(attacked_unit, "buff_system")
    local has_live = false

    if enemy_buff_extension and enemy_buff_extension.current_stacks then
        if (enemy_buff_extension:current_stacks("holy") or 0) > 0
            or (enemy_buff_extension:current_stacks("flamer_assault") or 0) > 0
        then
            has_live = true
        end
    end

    local has_cached = External.was_recently_holy_or_burning(attacked_unit)
    local afflicted = has_live or has_cached

    if bucket and afflicted then
        local now = _gameplay_time()

        bucket.total_afflicted = bucket.total_afflicted + 1

        if has_live then
            bucket.live_stacks = bucket.live_stacks + 1
        else
            bucket.cache_only_stacks = bucket.cache_only_stacks + 1
        end

        local rec = radiance_update_records[attacked_unit]

        if _is_same_radiance_update(rec, now) then
            rec.reported = true
            rec.bucket = bucket

            if rec.stripped and not rec.matched then
                bucket.stripped_same_t = bucket.stripped_same_t + 1
                rec.matched = true
            end
        else
            radiance_update_records[attacked_unit] = {
                update_seq = radiance_update_seq,
                t = now,
                reported = true,
                stripped = false,
                matched = false,
                bucket = bucket,
            }
        end
    end

    return afflicted
end

local function _process_dauntless_radiance_kill(attacked_unit, attacking_unit, attack_type, damage_profile)
    if not attacking_unit or attacking_unit == External.unit or not _in_owner_coherency(attacking_unit) then
        return
    end

    local talent_extension = _talent_extension(attacking_unit)

    if not _has_talent_buff(talent_extension, "dauntless_keystone_radiance_stamina_toughness_on_kill") then
        return
    end

    if not attacked_unit then
        External._diag.radiance_unknown_kills = External._diag.radiance_unknown_kills + 1
        External.observe_radiance_kill("ally", nil, attack_type, damage_profile)

        return
    end

    if External.observe_radiance_kill("ally", attacked_unit, attack_type, damage_profile) then
        _queue_percentage(dauntless_radiance_ally_fraction, false, "dauntless_talent", true, "dauntless_ally_radiance_kill", false)
    end
end

External.on_attack_result = function (attacked_unit, attacking_unit, attack_result, attack_type, damage_profile)
    local alive_units = ALIVE

    if not External.unit
        or not alive_units
        or not alive_units[External.unit]
        or attack_result ~= ATTACK_RESULT_DIED
    then
        return
    end

    _process_veteran_target_down(attacked_unit)
    _process_dauntless_radiance_kill(attacked_unit, attacking_unit, attack_type, damage_profile)
end

External.disable = function ()
    External.unit = nil
    External.buff_extension = nil
    External.toughness_extension = nil
    External.ctx = nil
    External.last_full = false
    External._prev_frame_full = false
    External.sustained_full = false

    _reset_observations()
end

return External
