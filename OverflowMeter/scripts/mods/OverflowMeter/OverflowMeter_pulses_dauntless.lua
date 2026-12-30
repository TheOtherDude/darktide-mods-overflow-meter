local mod = get_mod("OverflowMeter")
local AttackSettings = require("scripts/settings/damage/attack_settings")
local BuffSettings = require("scripts/settings/buff/buff_settings")
local Sources = mod._sources_dauntless
local Recovery = mod._recovery
local ExternalRecovery = mod._external_recovery

local ScriptUnit = ScriptUnit
local Managers = Managers
local math_max = math.max
local math_min = math.min

local ATTACK_RESULT_DIED = AttackSettings.attack_results.died
local ATTACK_TYPE_MELEE = AttackSettings.attack_types.melee
local ATTACK_TYPE_RANGED = AttackSettings.attack_types.ranged
local PROC_EVENT_ON_BLOCK = BuffSettings.proc_events and BuffSettings.proc_events.on_block or "on_block"

local BROADPHASE_RESULTS = {}

local Pulses = {
    enabled = false,
    unit = nil,
    buff_extension = nil,
    toughness_extension = nil,
    talent_extension = nil,
    unit_data_extension = nil,
    coherency_extension = nil,
    broadphase = nil,
    enemy_side_names = nil,
    has_ranged_ot = false,
    has_dodge_ot = false,
    has_sanctification_dt = false,
    has_spent_stamina = false,
    has_hardened_warrior = false,
    has_toughness_share = false,
    has_sanctification_aura = false,
    has_weakspot_toughness = false,
    has_block_toughness = false,
    has_on_hit_toughness = false,
    has_radiance_kill = false,
    has_auto_chastise_toughness = false,
    has_whip_toughness = false,
    pending_events = {},
    on_hit_next_fraction = 0,
    on_hit_targets = {},
    whip_casts = {},
    interval_trackers = {
        share = { instance = nil, last_next_t = nil },
        sanctification = { instance = nil, last_next_t = nil },
    },
    _diag = {
        whip_client_approx_casts = 0,
        radiance_unknown_kills = 0,
        auto_chastise_borderline_kills = 0,
    },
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

local function _reset_interval_tracker(tracker)
    tracker.instance = nil
    tracker.last_next_t = nil
end

local function _reset_on_hit_state()
    Pulses.on_hit_next_fraction = 0
    _clear_map(Pulses.on_hit_targets)
end

local function _reset_whip_state()
    _clear_array(Pulses.whip_casts)
end

local function _reset_transient_state()
    _clear_array(Pulses.pending_events)
    _reset_on_hit_state()
    _reset_whip_state()
    _reset_interval_tracker(Pulses.interval_trackers.share)
    _reset_interval_tracker(Pulses.interval_trackers.sanctification)
end

local function _has_talent_buff(talent_extension, buff_template_name)
    if not talent_extension or not talent_extension.buff_template_tier then
        return false
    end

    local tier = talent_extension:buff_template_tier(buff_template_name)

    return tier ~= nil and tier ~= 0
end

local function _has_special_rule(talent_extension, rule_name)
    if not talent_extension or not talent_extension.has_special_rule then
        return false
    end

    return talent_extension:has_special_rule(rule_name) and true or false
end

local function _now()
    local time_manager = Managers.time

    if time_manager and time_manager.has_timer and time_manager:has_timer("gameplay") then
        return time_manager:time("gameplay")
    end

    return 0
end

local function _refresh_broadphase(unit)
    local state_managers = Managers.state
    local extension_manager = state_managers and state_managers.extension

    if not extension_manager or not extension_manager.system then
        Pulses.broadphase = nil
        Pulses.enemy_side_names = nil

        return
    end

    local broadphase_system = extension_manager:system("broadphase_system")
    local side_system = extension_manager:system("side_system")
    local side = side_system and side_system.side_by_unit and side_system.side_by_unit[unit]

    Pulses.broadphase = broadphase_system and broadphase_system.broadphase or nil
    Pulses.enemy_side_names = side and side.relation_side_names and side:relation_side_names("enemy") or nil
end

-- Idempotent: called every GUARD_INTERVAL (1s) by HudElementOverflowMeter._check_supported.
-- Refreshes talent flags in place and only resets transient state on real unit/extension
-- replacement or when a specific talent flag turns off.
Pulses.set_context = function (unit, buff_extension, toughness_extension, talent_extension)
    local context_changed = not Pulses.enabled
        or unit ~= Pulses.unit
        or buff_extension ~= Pulses.buff_extension
        or toughness_extension ~= Pulses.toughness_extension
        or talent_extension ~= Pulses.talent_extension

    Pulses.enabled = true
    Pulses.unit = unit
    Pulses.buff_extension = buff_extension
    Pulses.toughness_extension = toughness_extension
    Pulses.talent_extension = talent_extension
    Pulses.coherency_extension = unit and ScriptUnit.has_extension(unit, "coherency_system") or nil

    if context_changed then
        Pulses.unit_data_extension = unit and ScriptUnit.has_extension(unit, "unit_data_system") or nil
        _reset_transient_state()
        _refresh_broadphase(unit)
    end

    local has_ranged_ot = _has_talent_buff(talent_extension, Sources.ranged_ot_buff_name)
    local has_dodge_ot = _has_talent_buff(talent_extension, Sources.dodge_ot_buff_name)
    local has_sanctification_dt = _has_talent_buff(talent_extension, Sources.sanctification_dt_buff_name)
    local has_spent_stamina = _has_talent_buff(talent_extension, Sources.spent_stamina_talent_buff_name)
    local has_hardened_warrior = _has_talent_buff(talent_extension, Sources.hardened_warrior_buff_name)
    local has_toughness_share = _has_talent_buff(talent_extension, Sources.toughness_share_buff_name)
    local has_sanctification_aura = _has_talent_buff(talent_extension, Sources.sanctification_aura_buff_name)
    local has_weakspot_toughness = _has_talent_buff(talent_extension, Sources.weakspot_buff_name)
    local has_block_toughness = _has_talent_buff(talent_extension, Sources.block_buff_name)
    local has_on_hit_toughness = _has_talent_buff(talent_extension, Sources.on_hit_buff_name)
    local has_radiance_kill = _has_talent_buff(talent_extension, Sources.radiance_kill_buff_name)
    local has_auto_chastise_toughness = _has_special_rule(talent_extension, Sources.auto_chastise_toughness_rule)
    local has_whip_toughness = _has_special_rule(talent_extension, Sources.whip_toughness_rule)

    if Pulses.has_on_hit_toughness and not has_on_hit_toughness then
        _reset_on_hit_state()
    end

    if Pulses.has_whip_toughness and not has_whip_toughness then
        _reset_whip_state()
    end

    if Pulses.has_toughness_share and not has_toughness_share then
        _reset_interval_tracker(Pulses.interval_trackers.share)
    end

    if Pulses.has_sanctification_aura and not has_sanctification_aura then
        _reset_interval_tracker(Pulses.interval_trackers.sanctification)
    end

    Pulses.has_ranged_ot = has_ranged_ot
    Pulses.has_dodge_ot = has_dodge_ot
    Pulses.has_sanctification_dt = has_sanctification_dt
    Pulses.has_spent_stamina = has_spent_stamina
    Pulses.has_hardened_warrior = has_hardened_warrior
    Pulses.has_toughness_share = has_toughness_share
    Pulses.has_sanctification_aura = has_sanctification_aura
    Pulses.has_weakspot_toughness = has_weakspot_toughness
    Pulses.has_block_toughness = has_block_toughness
    Pulses.has_on_hit_toughness = has_on_hit_toughness
    Pulses.has_radiance_kill = has_radiance_kill
    Pulses.has_auto_chastise_toughness = has_auto_chastise_toughness
    Pulses.has_whip_toughness = has_whip_toughness

    if has_sanctification_aura and not Pulses.broadphase then
        _refresh_broadphase(unit)
    end
end

Pulses.disable = function ()
    Pulses.enabled = false
    Pulses.unit = nil
    Pulses.buff_extension = nil
    Pulses.toughness_extension = nil
    Pulses.talent_extension = nil
    Pulses.unit_data_extension = nil
    Pulses.coherency_extension = nil
    Pulses.broadphase = nil
    Pulses.enemy_side_names = nil
    Pulses.has_ranged_ot = false
    Pulses.has_dodge_ot = false
    Pulses.has_sanctification_dt = false
    Pulses.has_spent_stamina = false
    Pulses.has_hardened_warrior = false
    Pulses.has_toughness_share = false
    Pulses.has_sanctification_aura = false
    Pulses.has_weakspot_toughness = false
    Pulses.has_block_toughness = false
    Pulses.has_on_hit_toughness = false
    Pulses.has_radiance_kill = false
    Pulses.has_auto_chastise_toughness = false
    Pulses.has_whip_toughness = false

    _reset_transient_state()
end

Pulses.consume_events = function (out)
    local pending = Pulses.pending_events
    local count = #pending

    for i = 1, count do
        out[#out + 1] = pending[i]
        pending[i] = nil
    end

    return count
end

Pulses.consume_burst = function ()
    return 0
end

Pulses.diagnostics = function ()
    return Pulses._diag
end

Pulses.reset_diagnostics = function ()
    local diag = Pulses._diag

    diag.whip_client_approx_casts = 0
    diag.radiance_unknown_kills = 0
    diag.auto_chastise_borderline_kills = 0
end

local function _count_coherency_allies(unit)
    local alive_units = ALIVE

    if not unit or not alive_units or not alive_units[unit] then
        return 0
    end

    local coherency_extension = ScriptUnit.has_extension(unit, "coherency_system")
    local units = coherency_extension and coherency_extension:in_coherence_units()

    if not units then
        return 0
    end

    local allies = 0

    for coherency_unit in pairs(units) do
        if coherency_unit ~= unit and alive_units[coherency_unit] and ScriptUnit.has_extension(coherency_unit, "toughness_system") then
            allies = allies + 1
        end
    end

    return allies
end

local FULL_TOUGHNESS_EPSILON = 0.999
local _attack_group_seq = 0

local function _next_attack_group_id()
    _attack_group_seq = _attack_group_seq + 1

    return _attack_group_seq
end

local function _snapshot_toughness_state()
    local toughness_extension = Pulses.toughness_extension

    if not toughness_extension then
        return nil, nil
    end

    local deficit = toughness_extension:toughness_damage()
    local is_full = toughness_extension:current_toughness_percent() >= FULL_TOUGHNESS_EPSILON

    return deficit, is_full
end

local function _queue_event(points, event_t, source, allies, deficit, is_full, group_id, bar_epoch, max_epoch, max_toughness)
    if not points or points <= 0 then
        return
    end

    local snap_deficit, snap_is_full = deficit, is_full

    if snap_deficit == nil or snap_is_full == nil then
        local cur_deficit, cur_is_full = _snapshot_toughness_state()

        if snap_deficit == nil then
            snap_deficit = cur_deficit
        end

        if snap_is_full == nil then
            snap_is_full = cur_is_full
        end
    end

    local snap_max = max_toughness

    if snap_max == nil and Pulses.toughness_extension then
        snap_max = Pulses.toughness_extension:max_toughness()
    end

    local pending = Pulses.pending_events

    pending[#pending + 1] = {
        points = points,
        t = event_t or _now(),
        source = source,
        allies = allies ~= nil and allies or _count_coherency_allies(Pulses.unit),
        deficit = snap_deficit,
        is_full = snap_is_full,
        group_id = group_id,
        bar_epoch = bar_epoch ~= nil and bar_epoch or mod._bar_epoch,
        max_epoch = max_epoch ~= nil and max_epoch or mod._max_epoch,
        max_toughness = snap_max,
    }
end

local function _compute_pulse_points(fraction, apply_replenish_stat_buffs, reason)
    if not fraction or fraction <= 0 or not Recovery.is_allowed(Pulses, reason) then
        return 0
    end

    local toughness_extension = Pulses.toughness_extension

    if not toughness_extension then
        return 0
    end

    local wanted = fraction * toughness_extension:max_toughness()

    if apply_replenish_stat_buffs then
        local buff_extension = Pulses.buff_extension
        local stat_buffs = buff_extension and buff_extension.stat_buffs and buff_extension:stat_buffs()

        if stat_buffs then
            wanted = wanted * (stat_buffs.toughness_replenish_modifier or 1) * (stat_buffs.toughness_replenish_multiplier or 1)
        end
    end

    return wanted > 0 and wanted or 0
end

local function _add_pulse(fraction, apply_replenish_stat_buffs, reason, event_t, source, allies, deficit, is_full, group_id)
    local wanted = _compute_pulse_points(fraction, apply_replenish_stat_buffs, reason)

    if wanted > 0 then
        _queue_event(wanted, event_t, source, allies, deficit, is_full, group_id)
    end
end

local function _add_melee_kill_pulse(event_t, group_id)
    if not Recovery.is_allowed(Pulses, nil) then
        return
    end

    local toughness_extension = Pulses.toughness_extension

    if not toughness_extension then
        return
    end

    local fraction = Sources.melee_kill_base_fraction
    local buff_extension = Pulses.buff_extension
    local stat_buffs = buff_extension and buff_extension.stat_buffs and buff_extension:stat_buffs()

    if stat_buffs then
        fraction = fraction
            * ((stat_buffs.toughness_melee_replenish or 1) + (stat_buffs.toughness_replenish_modifier or 1) - 1)
            * (stat_buffs.toughness_replenish_multiplier or 1)
    end

    if fraction > 0 then
        _queue_event(fraction * toughness_extension:max_toughness(), event_t, "melee_kill", nil, nil, nil, group_id)
    end
end

local function _is_ally(unit, target_unit)
    if not target_unit then
        return false
    end

    if target_unit == unit then
        return true
    end

    local state_managers = Managers.state
    local extension_manager = state_managers and state_managers.extension
    local side_system = extension_manager and extension_manager.system and extension_manager:system("side_system")

    return side_system and side_system.is_ally and side_system:is_ally(unit, target_unit) and true or false
end

local function _is_ranged_attack(attack_type, damage_profile)
    return attack_type == ATTACK_TYPE_RANGED or (damage_profile ~= nil and damage_profile.count_as_ranged_attack and true or false)
end

local function _is_resimulating(action)
    local unit_data_extension = action and action._unit_data_extension or Pulses.unit_data_extension

    return unit_data_extension and unit_data_extension.is_resimulating and true or false
end

local function _enemy_has_holy_or_burn(attacked_unit, attack_type, damage_profile)
    if ExternalRecovery and ExternalRecovery.observe_radiance_kill then
        return ExternalRecovery.observe_radiance_kill("owner", attacked_unit, attack_type, damage_profile)
    end

    if not attacked_unit then
        return false
    end

    local enemy_buff_extension = ScriptUnit.has_extension(attacked_unit, "buff_system")

    if enemy_buff_extension and enemy_buff_extension.current_stacks then
        if (enemy_buff_extension:current_stacks("holy") or 0) > 0
            or (enemy_buff_extension:current_stacks("flamer_assault") or 0) > 0
        then
            return true
        end
    end

    if ExternalRecovery and ExternalRecovery.was_recently_holy_or_burning then
        return ExternalRecovery.was_recently_holy_or_burning(attacked_unit)
    end

    return false
end

-- Returns total active continuous (per-dt) over-time fraction per second.
-- Interval buffs (1s discrete ticks) are handled separately in sample_interval_ticks.
Pulses.active_continuous_fraction = function (ctx)
    if not Pulses.enabled
        or not (Pulses.has_ranged_ot or Pulses.has_dodge_ot or Pulses.has_sanctification_dt or Pulses.has_spent_stamina or Pulses.has_hardened_warrior)
    then
        return 0
    end

    local check_ctx = ctx or Pulses

    if not Recovery.is_allowed(check_ctx, "dauntless_talent") then
        return 0
    end

    local buff_extension = check_ctx.buff_extension or Pulses.buff_extension
    local buffs = buff_extension and buff_extension.buffs and buff_extension:buffs()

    if not buffs then
        return 0
    end

    local total = 0
    local found_ranged = false
    local found_dodge = false
    local found_sanctification_dt = false
    local found_spent_stamina = false
    local found_hardened_warrior = false

    for i = 1, #buffs do
        local buff_instance = buffs[i]
        local template = buff_instance.template and buff_instance:template()
        local name = template and template.name

        if name == Sources.ranged_ot_buff_name and Pulses.has_ranged_ot and not found_ranged then
            if buff_instance.is_proc_active and buff_instance:is_proc_active() then
                found_ranged = true
                total = total + Sources.ranged_ot_rate
            end
        elseif name == Sources.dodge_ot_buff_name and Pulses.has_dodge_ot and not found_dodge then
            if buff_instance.is_proc_active and buff_instance:is_proc_active() then
                found_dodge = true
                total = total + Sources.dodge_ot_rate
            end
        elseif name == Sources.sanctification_dt_buff_name and Pulses.has_sanctification_dt and not found_sanctification_dt then
            if buff_instance.is_proc_active and buff_instance:is_proc_active() then
                found_sanctification_dt = true
                total = total + Sources.sanctification_dt_rate
            end
        elseif name == Sources.spent_stamina_active_buff_name and Pulses.has_spent_stamina and not found_spent_stamina then
            found_spent_stamina = true
            total = total + Sources.spent_stamina_rate
        elseif name == Sources.hardened_warrior_buff_name and Pulses.has_hardened_warrior and not found_hardened_warrior then
            if buff_instance.is_proc_active and buff_instance:is_proc_active() then
                found_hardened_warrior = true
                total = total + Sources.hardened_warrior_rate
            end
        end
    end

    return total
end

local function _count_sanctification_enemies(unit)
    local broadphase = Pulses.broadphase
    local enemy_side_names = Pulses.enemy_side_names
    local positions = POSITION_LOOKUP
    local player_pos = positions and unit and positions[unit]

    if not broadphase or not enemy_side_names or not player_pos then
        return 0
    end

    local num_hits = broadphase.query(broadphase, player_pos, Sources.sanctification_aura_range, BROADPHASE_RESULTS, enemy_side_names)
    local max_enemies = Sources.sanctification_aura_max_enemies
    local count = 0

    for i = 1, num_hits do
        local enemy_unit = BROADPHASE_RESULTS[i]

        if HEALTH_ALIVE and HEALTH_ALIVE[enemy_unit] then
            local enemy_buff_ext = ScriptUnit.has_extension(enemy_unit, "buff_system")

            if enemy_buff_ext and enemy_buff_ext.current_stacks then
                if (enemy_buff_ext:current_stacks("holy") or 0) > 0
                    or (enemy_buff_ext:current_stacks("flamer_assault") or 0) > 0
                then
                    count = count + 1

                    if count >= max_enemies then
                        break
                    end
                end
            end
        end
    end

    return count
end

-- Detects 1s IntervalBuff ticks by observing advances in buff_instance._next_interval_t.
-- Gated on sustained_full (full at previous sample, full now, and no intra-sample dip)
-- so below-full ticks observed via bar_gain are never double-counted.
Pulses.sample_interval_ticks = function (ctx, sustained_full, now)
    if not Pulses.enabled or (not Pulses.has_toughness_share and not Pulses.has_sanctification_aura) then
        return
    end

    local check_ctx = ctx or Pulses
    local buff_extension = check_ctx.buff_extension or Pulses.buff_extension
    local buffs = buff_extension and buff_extension.buffs and buff_extension:buffs()

    if not buffs then
        return
    end

    local share_buff = nil
    local sanctification_buff = nil

    for i = 1, #buffs do
        local buff_instance = buffs[i]
        local template = buff_instance.template and buff_instance:template()
        local name = template and template.name

        if name == Sources.toughness_share_buff_name then
            share_buff = buff_instance
        elseif name == Sources.sanctification_aura_buff_name then
            sanctification_buff = buff_instance
        end
    end

    local allowed = sustained_full and Recovery.is_allowed(check_ctx, "dauntless_talent")
    local event_t = now or _now()

    local share_tracker = Pulses.interval_trackers.share

    if Pulses.has_toughness_share and share_buff then
        local next_t = share_buff._next_interval_t

        if share_tracker.instance ~= share_buff then
            share_tracker.instance = share_buff
            share_tracker.last_next_t = next_t
        elseif next_t and share_tracker.last_next_t and next_t > share_tracker.last_next_t then
            share_tracker.last_next_t = next_t

            if allowed then
                local coherency_ext = Pulses.coherency_extension or (Pulses.unit and ScriptUnit.has_extension(Pulses.unit, "coherency_system"))
                local num_units = coherency_ext and coherency_ext.num_units_in_coherency and coherency_ext:num_units_in_coherency() or 0
                local num_others = math_max(num_units - 1, 0)

                if num_others > 0 then
                    _add_pulse(Sources.toughness_share_fraction_per_ally * num_others, true, "dauntless_talent", event_t, "dauntless_toughness_share")
                end
            end
        end
    else
        _reset_interval_tracker(share_tracker)
    end

    local sanc_tracker = Pulses.interval_trackers.sanctification

    if Pulses.has_sanctification_aura and sanctification_buff then
        local next_t = sanctification_buff._next_interval_t

        if sanc_tracker.instance ~= sanctification_buff then
            sanc_tracker.instance = sanctification_buff
            sanc_tracker.last_next_t = next_t
        elseif next_t and sanc_tracker.last_next_t and next_t > sanc_tracker.last_next_t then
            sanc_tracker.last_next_t = next_t

            if allowed then
                local count = _count_sanctification_enemies(Pulses.unit)

                if count > 0 then
                    local frac = math_min(count * Sources.sanctification_aura_per_enemy, Sources.sanctification_aura_max)

                    _add_pulse(frac, true, "dauntless_talent", event_t, "dauntless_sanctification_toughness")
                end
            end
        end
    else
        _reset_interval_tracker(sanc_tracker)
    end
end

-- Per-block Expert Duellist tracking via server-authoritative on_block proc events
-- (rpc_player_blocked_attack on clients), avoiding same-frame _set_proc_active_start_time coalescing.
Pulses.on_proc_event = function (buff_extension, event, params)
    if not Pulses.enabled or buff_extension ~= Pulses.buff_extension then
        return
    end

    if event == PROC_EVENT_ON_BLOCK and Pulses.has_block_toughness then
        _add_pulse(Sources.block_fraction, true, "dauntless_talent", _now(), "dauntless_block_toughness")
    end
end

Pulses.on_proc_active = function (buff_extension, index)
    if not Pulses.enabled or buff_extension ~= Pulses.buff_extension then
        return
    end

    local buff_instance = index and buff_extension._buffs_by_index and buff_extension._buffs_by_index[index]

    if not buff_instance or not buff_instance.template_name then
        return
    end

    local template_name = buff_instance:template_name()
    local now = _now()
    local template_context = buff_instance.template_context and buff_instance:template_context()
    local override_data = template_context and template_context.template_override_data

    -- Momentum blessings: read tier override buff_data.replenish_percentage with ignore_stat_buffs = false.
    -- Skip if unknown tier instead of falling back to the generic 0.5 base default.
    if Sources.multi_hit_toughness_templates[template_name] then
        local buff_data = override_data and override_data.buff_data
        local replenish_percentage = buff_data and buff_data.replenish_percentage

        if replenish_percentage and replenish_percentage > 0 then
            _add_pulse(replenish_percentage, true, nil, now, "weapon_momentum")
        end

        return
    end

    if not Sources.weapon_toughness_proc_templates[template_name] then
        return
    end

    local template = buff_instance.template and buff_instance:template()
    local fixed_percentage = override_data and override_data.toughness_fixed_percentage or template and template.toughness_fixed_percentage

    if not fixed_percentage or fixed_percentage <= 0 then
        return
    end

    if Sources.continuous_fire_templates[template_name] then
        local fire_step = buff_instance.visual_stack_count and buff_instance:visual_stack_count() or 1

        if fire_step < 1 then
            fire_step = 1
        end

        fixed_percentage = fixed_percentage * math_min(fire_step, Sources.max_continuous_fire_steps)
    end

    _add_pulse(fixed_percentage, false, nil, now, "weapon_blessing")
end

local function _prune_whip_casts(now)
    local casts = Pulses.whip_casts
    local write_idx = 1

    for i = 1, #casts do
        local cast = casts[i]

        if not cast.expires_at or now <= cast.expires_at then
            casts[write_idx] = cast
            write_idx = write_idx + 1
        end
    end

    for i = write_idx, #casts do
        casts[i] = nil
    end
end

local function _record_whip_hit(attacked_unit, now)
    _prune_whip_casts(now)

    local casts = Pulses.whip_casts
    local max_hits = Sources.whip_max_hits

    for i = 1, #casts do
        local cast = casts[i]
        local eligible = (not cast.finished_at)
            or (not cast.is_server and cast.expires_at and now <= cast.expires_at and cast.emitted_hits < max_hits)

        if eligible and (not attacked_unit or not cast.hit_targets[attacked_unit]) then
            if attacked_unit then
                cast.hit_targets[attacked_unit] = true
            end

            cast.hits = cast.hits + 1

            -- Only emit here if this is a late remote-client report arriving after finish.
            -- Stamp with cast.finished_at and cast.finished_allies to tie it to the finish event.
            if cast.finished_at and not cast.is_server then
                local new_capped = math_min(cast.hits, max_hits)
                local delta = new_capped - cast.emitted_hits

                if delta > 0 then
                    cast.emitted_hits = new_capped

                    local points_per_hit = cast.finished_points_per_hit or 0

                    if points_per_hit > 0 then
                        _queue_event(
                            delta * points_per_hit,
                            cast.finished_at,
                            "dauntless_whip_late",
                            cast.finished_allies,
                            cast.finished_deficit,
                            cast.finished_is_full,
                            nil,
                            cast.finished_bar_epoch,
                            cast.finished_max_epoch,
                            cast.finished_max_toughness
                        )
                    end
                end
            end

            return
        end
    end
end

Pulses.on_attack_result = function (damage_profile, attacked_unit, attacking_unit, attack_direction, hit_world_position, hit_weakspot, damage, attack_result, attack_type, damage_efficiency, is_critical_strike)
    if not Pulses.enabled or attacking_unit ~= Pulses.unit then
        return
    end

    local unit = Pulses.unit

    if _is_ally(unit, attacked_unit) then
        return
    end

    local now = _now()
    local profile_name = damage_profile and damage_profile.name

    -- Finish-aligned Whip hit collection (server counts directly at finish; client uses reports).
    if Pulses.has_whip_toughness and profile_name and Sources.whip_damage_profiles[profile_name] then
        _record_whip_hit(attacked_unit, now)
    end

    local is_melee = attack_type == ATTACK_TYPE_MELEE
    local is_ranged = _is_ranged_attack(attack_type, damage_profile)
    local attack_group_id = _next_attack_group_id()

    -- Toughness on hit (4% -> 3% -> 2% -> 1% per unique enemy target per sweep/shot).
    -- Requires a non-nil target and honors skip_on_hit_proc; kill path below stays independent.
    if Pulses.has_on_hit_toughness
        and attacked_unit ~= nil
        and Pulses.on_hit_next_fraction > 0
        and (is_melee or is_ranged)
        and not (damage_profile and damage_profile.skip_on_hit_proc)
        and not Pulses.on_hit_targets[attacked_unit]
    then
        local fraction = Pulses.on_hit_next_fraction

        Pulses.on_hit_targets[attacked_unit] = true
        Pulses.on_hit_next_fraction = math_max(fraction - Sources.on_hit_decay_fraction, 0)

        _add_pulse(fraction, true, "dauntless_talent", now, "dauntless_on_hit", nil, nil, nil, attack_group_id)
    end

    if attack_result ~= ATTACK_RESULT_DIED then
        return
    end

    if is_melee then
        _add_melee_kill_pulse(now, attack_group_id)
    end

    -- Weakspot kill toughness has no cooldown_duration -> procs on EVERY weakspot kill.
    if Pulses.has_weakspot_toughness and hit_weakspot then
        _add_pulse(Sources.weakspot_fraction, true, "dauntless_talent", now, "dauntless_weakspot_kill", nil, nil, nil, attack_group_id)
    end

    -- Radiance kill toughness (owner gets 5% on holy/burning kill).
    if Pulses.has_radiance_kill then
        if not attacked_unit then
            Pulses._diag.radiance_unknown_kills = Pulses._diag.radiance_unknown_kills + 1

            if ExternalRecovery and ExternalRecovery.observe_radiance_kill then
                ExternalRecovery.observe_radiance_kill("owner", nil, attack_type, damage_profile)
            end
        elseif _enemy_has_holy_or_burn(attacked_unit, attack_type, damage_profile) then
            _add_pulse(Sources.radiance_owner_fraction, true, "dauntless_talent", now, "dauntless_radiance_kill", nil, nil, nil, attack_group_id)
        end
    end

    -- Auto-Chastise kill toughness (5% on melee or ranged kill at >= 8 stacks).
    if Pulses.has_auto_chastise_toughness and (is_melee or is_ranged) then
        local buff_extension = Pulses.buff_extension
        local stacks = buff_extension and buff_extension.current_stacks
            and (buff_extension:current_stacks(Sources.auto_chastise_stack_buff_name) or 0)
            or 0

        if is_melee and stacks >= (Sources.auto_chastise_needed_stacks - 2) and stacks <= Sources.auto_chastise_needed_stacks then
            Pulses._diag.auto_chastise_borderline_kills = Pulses._diag.auto_chastise_borderline_kills + 1
        end

        if stacks >= Sources.auto_chastise_needed_stacks then
            _add_pulse(Sources.auto_chastise_fraction, true, "dauntless_talent", now, "dauntless_auto_chastise_kill", nil, nil, nil, attack_group_id)
        end
    end
end

Pulses.on_attack_action_start = function (player_unit, action)
    if not Pulses.enabled or not Pulses.has_on_hit_toughness or player_unit ~= Pulses.unit or _is_resimulating(action) then
        return
    end

    Pulses.on_hit_next_fraction = Sources.on_hit_initial_fraction
    _clear_map(Pulses.on_hit_targets)
end

Pulses.on_whip_start = function (action)
    if not Pulses.enabled or not Pulses.has_whip_toughness or action._player_unit ~= Pulses.unit or _is_resimulating(action) then
        return
    end

    local now = _now()

    _prune_whip_casts(now)

    Pulses.whip_casts[#Pulses.whip_casts + 1] = {
        action = action,
        hits = 0,
        hit_targets = {},
        emitted_hits = 0,
        finished_at = nil,
        expires_at = nil,
        is_server = action._is_server and true or false,
    }
end

Pulses.on_whip_finish = function (action)
    if not Pulses.enabled or not Pulses.has_whip_toughness or action._player_unit ~= Pulses.unit or _is_resimulating(action) then
        return
    end

    local now = _now()
    local casts = Pulses.whip_casts
    local match_idx = nil

    for i = 1, #casts do
        local cast = casts[i]

        if not cast.finished_at and (cast.action == action or match_idx == nil) then
            match_idx = i

            if cast.action == action then
                break
            end
        end
    end

    local max_hits = Sources.whip_max_hits

    if action._is_server then
        local hits = math_min(action._num_hits or 0, max_hits)

        if hits > 0 then
            _add_pulse(hits * Sources.whip_fraction_per_hit, true, "dauntless_whip", now, "dauntless_whip_server")
        end

        if match_idx then
            table.remove(casts, match_idx)
        end

        return
    end

    local cast = match_idx and casts[match_idx]

    if not cast then
        cast = {
            action = action,
            hits = 0,
            hit_targets = {},
            emitted_hits = 0,
            is_server = false,
        }
        casts[#casts + 1] = cast
    end

    cast.finished_at = now
    cast.finished_allies = _count_coherency_allies(Pulses.unit)
    cast.finished_deficit, cast.finished_is_full = _snapshot_toughness_state()
    cast.finished_bar_epoch = mod._bar_epoch
    cast.finished_max_epoch = mod._max_epoch
    cast.finished_max_toughness = Pulses.toughness_extension and Pulses.toughness_extension:max_toughness() or nil
    cast.finished_points_per_hit = _compute_pulse_points(Sources.whip_fraction_per_hit, true, "dauntless_whip")
    cast.expires_at = now + Sources.whip_late_window

    local capped = math_min(cast.hits, max_hits)

    cast.emitted_hits = capped
    Pulses._diag.whip_client_approx_casts = Pulses._diag.whip_client_approx_casts + 1

    if capped > 0 and cast.finished_points_per_hit > 0 then
        _queue_event(
            capped * cast.finished_points_per_hit,
            now,
            "dauntless_whip_client",
            cast.finished_allies,
            cast.finished_deficit,
            cast.finished_is_full,
            nil,
            cast.finished_bar_epoch,
            cast.finished_max_epoch,
            cast.finished_max_toughness
        )
    end
end

if CLASS and CLASS.ActionSweep then
    mod:hook_safe(CLASS.ActionSweep, "start", function (self)
        Pulses.on_attack_action_start(self._player_unit, self)
    end)
end

if CLASS and CLASS.ActionShoot then
    mod:hook_safe(CLASS.ActionShoot, "start", function (self)
        Pulses.on_attack_action_start(self._player_unit, self)
    end)
end

if CLASS and CLASS.ActionDauntlessWhip then
    mod:hook_safe(CLASS.ActionDauntlessWhip, "start", function (self)
        Pulses.on_whip_start(self)
    end)

    mod:hook_safe(CLASS.ActionDauntlessWhip, "finish", function (self)
        Pulses.on_whip_finish(self)
    end)
end

return Pulses
