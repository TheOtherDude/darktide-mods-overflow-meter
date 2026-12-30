--- Shared client-safe weapon blessing Toughness tracker across all supported archetypes.
--
-- Darktide's `ProcBuff.skip_send_active_time_rpc` skips client RPCs whenever `active_duration`
-- and `cooldown_duration` are both nil. Momentum (`cooldown_duration = 0.12`) stays on
-- `on_proc_active`; all other Toughness blessings are driven by `PlayerUnitBuffExtension.add_proc_event`
-- (guarded against `is_resimulating`) plus client `AttackReportManager` kill correlation.
--
-- Archetype pulse modules register an emitter `emit(ev)` taking a named table:
--   { fraction, apply_stat_buffs, t, source, group_id }
-- module: OverflowMeter_blessings
-- alias: Blessings
local AttackSettings = require("scripts/settings/damage/attack_settings")
local BuffSettings = require("scripts/settings/buff/buff_settings")

local ok_ds, DamageSettings = pcall(require, "scripts/settings/damage/damage_settings")
local CLOSE_RANGE_SQ = (ok_ds and DamageSettings and DamageSettings.ranged_close_squared) or 156.25

local Managers = Managers
local NetworkConstants = NetworkConstants
local POSITION_LOOKUP = POSITION_LOOKUP
local ScriptUnit = ScriptUnit
local Unit = Unit
local Vector3 = Vector3
local math_floor = math.floor
local math_min = math.min
local pairs = pairs
local string_sub = string.sub
local type = type

local ATTACK_RESULT_DIED = AttackSettings and AttackSettings.attack_results and AttackSettings.attack_results.died or "died"
local ATTACK_TYPE_MELEE = AttackSettings and AttackSettings.attack_types and AttackSettings.attack_types.melee or "melee"
local ATTACK_TYPE_RANGED = AttackSettings and AttackSettings.attack_types and AttackSettings.attack_types.ranged or "ranged"
local ATTACK_TYPE_BUFF = AttackSettings and AttackSettings.attack_types and AttackSettings.attack_types.buff or "buff"

local pe = BuffSettings and BuffSettings.proc_events or {}
local EV_WINDUP = pe.on_windup_trigger or "on_windup_trigger"
local EV_HIT = pe.on_hit or "on_hit"
local EV_KILL = pe.on_kill or "on_kill"
local EV_SWEEP_START = pe.on_sweep_start or "on_sweep_start"
local EV_SWEEP_FINISH = pe.on_sweep_finish or "on_sweep_finish"
local EV_WIELD = pe.on_wield or "on_wield"
local EV_AMMO = pe.on_ammo_consumed or "on_ammo_consumed"

local BESPOKE_PREFIX = "weapon_trait_bespoke_"
local BESPOKE_PREFIX_LEN = #BESPOKE_PREFIX
local HIT_RING_CAPACITY = 32
local HIT_CORRELATION_TTL = 1.0
local HOST_KILL_GROUP_TTL = 0.05

-- Verified unique across all Darktide 1.14.3 buff templates (zero non-blessing matches).
local FAMILY_SUFFIXES = {
    { "_toughness_recovery_on_multiple_hits", "momentum" },
    { "_toughness_recovery_on_chained_attacks", "confident_strike" },
    { "_toughness_on_hit_based_on_charge_time", "slow_and_steady" },
    { "_regain_toughness_on_multiple_hits_by_weapon_special", "powersword_special" },
    { "_toughness_on_continuous_fire", "inspiring_barrage" },
    { "_toughness_on_elite_kills", "gloryhunter" },
    { "_toughness_on_crit_kills", "reassuringly_accurate" },
    { "_toughness_on_close_range_kills", "born_in_blood" },
}

local KILL_FAMILIES = {
    gloryhunter = true,
    reassuringly_accurate = true,
    born_in_blood = true,
}

local NON_WEAPON_PROFILES = {
    dauntless_whip = true,
    dauntless_whip_flay = true,
    dauntless_whip_electrocution = true,
    cryptic_discharge_explosion = true,
    veteran_combat_ability_stagger = true,
    close_frag_grenade = true,
    frag_grenade = true,
    close_krak_grenade = true,
    krak_grenade = true,
    smoke_grenade = true,
}

local family_cache = {}

local function _classify(name)
    if not name then
        return nil
    end

    local cached = family_cache[name]

    if cached ~= nil then
        return cached or nil
    end

    local matched = false

    if string_sub(name, 1, BESPOKE_PREFIX_LEN) == BESPOKE_PREFIX then
        for i = 1, #FAMILY_SUFFIXES do
            local entry = FAMILY_SUFFIXES[i]
            local suffix = entry[1]

            if string_sub(name, -#suffix) == suffix then
                matched = entry[2]
                break
            end
        end
    end

    family_cache[name] = matched

    return matched or nil
end

-- ----------------------------------------------------------------------------
-- State & lifecycle
-- ----------------------------------------------------------------------------

local Blessings = {
    enabled = false,
    unit = nil,
    buff_extension = nil,
    unit_data_extension = nil,
    emit = nil,
    alloc_group_id = nil,
    _diag = {
        uncorrelated_item_kills = 0,
        ambiguous_item_kills = 0,
        unknown_target_kills = 0,
    },
}

-- Weak-key per-buff-instance state (counter / windup steps / armed flag / prev fire steps)
-- and host attack-group correlation between `on_kill` and `add_attack_result`.
local instance_state = setmetatable({}, { __mode = "k" })
local host_kill_groups = setmetatable({}, { __mode = "k" })

local hit_ring = {}
local hit_ring_head = 0
local hit_ring_count = 0

local function _reset_transient_state()
    for k in pairs(instance_state) do
        instance_state[k] = nil
    end

    for k in pairs(host_kill_groups) do
        host_kill_groups[k] = nil
    end

    for i = 1, HIT_RING_CAPACITY do
        hit_ring[i] = nil
    end

    hit_ring_head = 0
    hit_ring_count = 0
end

Blessings.set_context = function (unit, buff_extension, emitter, alloc_group_id)
    local changed = not Blessings.enabled
        or unit ~= Blessings.unit
        or buff_extension ~= Blessings.buff_extension

    Blessings.enabled = true
    Blessings.unit = unit
    Blessings.buff_extension = buff_extension
    Blessings.emit = emitter
    Blessings.alloc_group_id = alloc_group_id

    if changed then
        Blessings.unit_data_extension = unit and ScriptUnit.has_extension(unit, "unit_data_system") or nil
        _reset_transient_state()
    end
end

Blessings.disable = function ()
    Blessings.enabled = false
    Blessings.unit = nil
    Blessings.buff_extension = nil
    Blessings.unit_data_extension = nil
    Blessings.emit = nil
    Blessings.alloc_group_id = nil
    _reset_transient_state()
end

Blessings.disable_if_owner = function (emitter)
    if Blessings.emit == emitter then
        Blessings.disable()
    end
end

Blessings.reset_diagnostics = function ()
    Blessings._diag.uncorrelated_item_kills = 0
    Blessings._diag.ambiguous_item_kills = 0
    Blessings._diag.unknown_target_kills = 0
end

Blessings.diagnostics = function ()
    return Blessings._diag
end

-- ----------------------------------------------------------------------------
-- Helpers
-- ----------------------------------------------------------------------------

local function _now()
    local tm = Managers and Managers.time

    return tm and tm.has_timer and tm:has_timer("gameplay") and tm:time("gameplay") or 0
end

local function _is_server(ext)
    ext = ext or Blessings.buff_extension

    if ext and ext._is_server ~= nil then
        return ext._is_server and true or false
    end

    local gs = Managers and Managers.state and Managers.state.game_session

    return gs and gs.is_server and gs:is_server() and true or false
end

local function _emit(fraction, apply_stat_buffs, t, source, group_id)
    if Blessings.emit and fraction and fraction > 0 then
        Blessings.emit({
            fraction = fraction,
            apply_stat_buffs = apply_stat_buffs and true or false,
            t = t or _now(),
            source = source,
            group_id = group_id,
        })
    end
end

local function _buff_name(buff)
    if buff.template_name then
        return buff:template_name()
    end

    local tpl = buff.template and buff:template()

    return tpl and tpl.name or nil
end

local function _fixed_pct(buff, ctx, tpl)
    local ov = ctx and ctx.template_override_data
    local v = (ov and ov.toughness_fixed_percentage) or (tpl and tpl.toughness_fixed_percentage)

    return v and v > 0 and v or nil
end

local function _is_wielded(ctx, data)
    local slot = ctx and ctx.item_slot_name

    if not slot then
        return false
    end

    local ude = Blessings.unit_data_extension
    local inv = ude and ude.read_component and ude:read_component("inventory")

    if inv and inv.wielded_slot ~= nil then
        return inv.wielded_slot == slot
    end

    inv = data and data.inventory_component

    return inv ~= nil and inv.wielded_slot == slot
end

local function _item_matches(item_name, ctx)
    local buff_item = ctx and ctx.item and ctx.item.name

    return item_name ~= nil and buff_item ~= nil and item_name == buff_item
end

local function _is_ranged(attack_type, profile)
    return attack_type == ATTACK_TYPE_RANGED
        or (profile ~= nil and profile.count_as_ranged_attack and true or false)
end

local function _within_close_range(pos, unit, is_boxed)
    if not pos or not unit then
        return false
    end

    if is_boxed then
        local ok, unboxed = pcall(function ()
            return pos:unbox()
        end)

        pos = ok and unboxed or nil
    end

    local origin = POSITION_LOOKUP and POSITION_LOOKUP[unit]
        or (Unit and Unit.world_position and Unit.world_position(unit, 1))

    if not pos or not origin then
        return false
    end

    local d2

    if Vector3 and Vector3.distance_squared then
        d2 = Vector3.distance_squared(pos, origin)
    else
        local dx = (pos.x or pos[1] or 0) - (origin.x or origin[1] or 0)
        local dy = (pos.y or pos[2] or 0) - (origin.y or origin[2] or 0)
        local dz = (pos.z or pos[3] or 0) - (origin.z or origin[3] or 0)

        d2 = dx * dx + dy * dy + dz * dz
    end

    return d2 <= CLOSE_RANGE_SQ
end

local function _eval_kill_blessing(family, buff, is_elite, is_crit, is_ranged, pos, unit, is_boxed, t, group_id)
    local ctx = buff.template_context and buff:template_context()
    local tpl = buff.template and buff:template()
    local fixed = _fixed_pct(buff, ctx, tpl)

    if not fixed then
        return
    end

    if family == "gloryhunter" and is_elite then
        _emit(fixed, false, t, "blessing_gloryhunter", group_id)
    elseif family == "reassuringly_accurate" and is_crit then
        _emit(fixed, false, t, "blessing_reassuringly_accurate", group_id)
    elseif family == "born_in_blood" and is_ranged and _within_close_range(pos, unit, is_boxed) then
        _emit(fixed, false, t, "blessing_born_in_blood", group_id)
    end
end

local function _correlate_hit(target, profile_name, attack_type, now)
    if not target or hit_ring_count <= 0 then
        return "none", nil
    end

    local fallback_item, fallback_found = nil, false
    local ambiguous_item, ambiguous_found = nil, false
    local idx = hit_ring_head

    for _ = 1, hit_ring_count do
        local e = hit_ring[idx]

        if e and (now - e.t) <= HIT_CORRELATION_TTL and e.target == target then
            if profile_name ~= nil and e.profile_name == profile_name then
                return "exact", e.item_name
            elseif profile_name == nil or e.profile_name == nil then
                if not fallback_found then
                    fallback_found, fallback_item = true, e.item_name
                end
            elseif attack_type == ATTACK_TYPE_BUFF and not ambiguous_found then
                ambiguous_found, ambiguous_item = true, e.item_name
            end
        end

        idx = idx > 1 and (idx - 1) or HIT_RING_CAPACITY
    end

    if fallback_found then
        return "exact", fallback_item
    end

    return ambiguous_found and "ambiguous" or "none", ambiguous_item
end

-- ----------------------------------------------------------------------------
-- Public entry points
-- ----------------------------------------------------------------------------

--- Returns and consumes a shared attack group ID allocated by host `on_kill` for `attacked_unit`.
Blessings.consume_host_kill_group = function (attacked_unit, now)
    local rec = attacked_unit and host_kill_groups[attacked_unit]

    if not rec then
        return nil
    end

    host_kill_groups[attacked_unit] = nil

    return ((now or _now()) - rec.t) <= HOST_KILL_GROUP_TTL and rec.group_id or nil
end

--- Handles `_set_proc_active_start_time` for Momentum only (`cooldown_duration = 0.12`).
Blessings.on_proc_active = function (buff_extension, index)
    if not Blessings.enabled or buff_extension ~= Blessings.buff_extension then
        return
    end

    local buff = index and buff_extension._buffs_by_index and buff_extension._buffs_by_index[index]

    if not buff or _classify(_buff_name(buff)) ~= "momentum" then
        return
    end

    local ctx = buff.template_context and buff:template_context()
    local pct = ctx and ctx.template_override_data and ctx.template_override_data.buff_data
        and ctx.template_override_data.buff_data.replenish_percentage

    -- Never fall back to the generic 0.5 base template default when tier override is absent.
    if pct and pct > 0 then
        _emit(pct, true, _now(), "weapon_momentum", nil)
    end
end

--- Dispatched from `PlayerUnitBuffExtension.add_proc_event` for the active local player.
-- Immediately copies required fields from `params` (recycled by engine) and ignores re-simulation.
Blessings.on_proc_event = function (buff_extension, event, params)
    if not Blessings.enabled or buff_extension ~= Blessings.buff_extension then
        return
    end

    local ude = Blessings.unit_data_extension

    if ude and ude.is_resimulating then
        return
    end

    local buffs = buff_extension.buffs and buff_extension:buffs() or buff_extension._buffs_by_index

    if not buffs then
        return
    end

    local now = _now()
    local is_server = _is_server(buff_extension)

    -- Copy only the primitives/references needed for this event before touching state.
    local attack_type = params and params.attack_type
    local item_name = params and params.attacking_item and params.attacking_item.name or nil
    local target_number = params and params.target_number
    local attacked_unit = params and params.attacked_unit
    local profile = params and params.damage_profile
    local profile_name = profile and profile.name or nil
    local num_hit_units = params and params.num_hit_units or 0
    local combo_count = params and params.combo_count or 0
    local is_special = params and params.is_weapon_special_active and true or false
    local new_slot = params and params.new_wielded_slot
    local is_elite = params and params.tags and params.tags.elite and true or false
    local is_crit = params and params.is_critical_strike and true or false
    local hit_pos = params and params.hit_world_position
    local attacking_unit = params and params.attacking_unit or Blessings.unit

    if event == EV_KILL then
        if not is_server or (params and params.attack_result ~= nil and params.attack_result ~= ATTACK_RESULT_DIED) then
            return
        end
    end

    local has_kill_blessing = false
    local host_group_id = nil

    for _, buff in pairs(buffs) do
        local family = _classify(_buff_name(buff))

        if family then
            local ctx = buff.template_context and buff:template_context()
            local data = buff.template_data and buff:template_data()
            local tpl = buff.template and buff:template()

            if event == EV_SWEEP_FINISH then
                if family == "confident_strike" and _is_wielded(ctx, data) then
                    local next_count = (num_hit_units > 0 and combo_count > 0) and ((instance_state[buff] or 0) + 1) or 1

                    instance_state[buff] = next_count

                    if next_count > 1 then
                        _emit(_fixed_pct(buff, ctx, tpl), false, now, "blessing_confident_strike", nil)
                    end
                elseif (family == "slow_and_steady" or family == "powersword_special") and _is_wielded(ctx, data) then
                    instance_state[buff] = nil
                end
            elseif event == EV_WINDUP then
                if family == "slow_and_steady" and _is_wielded(ctx, data) then
                    instance_state[buff] = (instance_state[buff] or 0) + 1
                end
            elseif event == EV_SWEEP_START then
                if family == "powersword_special" and _is_wielded(ctx, data) then
                    instance_state[buff] = is_special
                end
            elseif event == EV_WIELD then
                if family == "slow_and_steady" or family == "powersword_special" then
                    local slot = ctx and ctx.item_slot_name

                    if not slot or _is_wielded(ctx, data) or (new_slot ~= nil and new_slot ~= slot) then
                        instance_state[buff] = nil
                    end
                end
            elseif event == EV_HIT then
                if family == "slow_and_steady" then
                    -- Mirrors `specific_check_proc_funcs[on_hit]`: no extra post-swap slot check.
                    local steps = instance_state[buff] or 0

                    if steps > 0 and attack_type == ATTACK_TYPE_MELEE and _item_matches(item_name, ctx) then
                        instance_state[buff] = nil

                        local fixed = _fixed_pct(buff, ctx, tpl)

                        if fixed then
                            _emit(fixed * math_min(steps, 3), false, now, "blessing_slow_and_steady", nil)
                        end
                    end
                elseif family == "powersword_special" then
                    if instance_state[buff] and _is_wielded(ctx, data) and attack_type == ATTACK_TYPE_MELEE and _item_matches(item_name, ctx) then
                        local bd = (ctx and ctx.template_override_data and ctx.template_override_data.buff_data)
                            or (data and data.buff_data) or (tpl and tpl.buff_data)

                        if target_number and target_number >= (bd and bd.required_num_hits or 3) then
                            instance_state[buff] = false
                            _emit(_fixed_pct(buff, ctx, tpl), false, now, "blessing_powersword_special", nil)
                        end
                    end
                elseif KILL_FAMILIES[family] then
                    has_kill_blessing = true
                end
            elseif event == EV_AMMO then
                if family == "inspiring_barrage" and _is_wielded(ctx, data) and tpl then
                    local steps = 0

                    if tpl.use_combo then
                        local wa = (data and data.weapon_action_component)
                            or (ude and ude.read_component and ude:read_component("weapon_action"))

                        steps = wa and wa.combo_count or 0
                    else
                        local ss = (data and data.shooting_status_component)
                            or (ude and ude.read_component and ude:read_component("shooting_status"))
                        local step_size = (tpl.continuous_fire_step_func and tpl.continuous_fire_step_func(data, ctx))
                            or tpl.continuous_fire_step or 1

                        steps = step_size ~= 0 and math_floor((ss and ss.num_shots or 0) / step_size) or 0
                    end

                    local prev = instance_state[buff] or 0
                    local max_combo = NetworkConstants and NetworkConstants.action_combo_count and NetworkConstants.action_combo_count.max or 15
                    local should_pay = (tpl.use_combo and steps == max_combo) or (prev < steps)

                    instance_state[buff] = steps

                    if should_pay and steps > 0 then
                        local fixed = _fixed_pct(buff, ctx, tpl)

                        if fixed then
                            _emit(fixed * math_min(steps, 5), false, now, "blessing_inspiring_barrage", nil)
                        end
                    end
                end
            elseif event == EV_KILL then
                if KILL_FAMILIES[family] and _is_wielded(ctx, data) and _item_matches(item_name, ctx) then
                    if host_group_id == nil and Blessings.alloc_group_id then
                        local existing = attacked_unit and host_kill_groups[attacked_unit]

                        if existing and (now - existing.t) <= HOST_KILL_GROUP_TTL then
                            host_group_id = existing.group_id
                        else
                            host_group_id = Blessings.alloc_group_id()

                            if attacked_unit then
                                host_kill_groups[attacked_unit] = { group_id = host_group_id, t = now }
                            end
                        end
                    end

                    _eval_kill_blessing(family, buff, is_elite, is_crit, _is_ranged(attack_type, profile), hit_pos, attacking_unit, true, now, host_group_id)
                end
            end
        end
    end

    if event == EV_HIT and has_kill_blessing and not is_server and attacked_unit then
        hit_ring_head = (hit_ring_head % HIT_RING_CAPACITY) + 1
        hit_ring[hit_ring_head] = {
            target = attacked_unit,
            profile_name = profile_name,
            item_name = item_name,
            t = now,
        }

        if hit_ring_count < HIT_RING_CAPACITY then
            hit_ring_count = hit_ring_count + 1
        end
    end
end

--- Client-only kill-blessing correlation called by the active pulse module on local kills.
-- Host sessions pay authoritatively in `on_proc_event(on_kill)` and return immediately here.
Blessings.on_kill_attack_report = function (damage_profile, attacked_unit, attacking_unit, hit_world_position, attack_type, is_critical_strike, event_t, group_id)
    if not Blessings.enabled or attacking_unit ~= Blessings.unit or attacked_unit == attacking_unit then
        return
    end

    local ext = Blessings.buff_extension

    if _is_server(ext) then
        return
    end

    local buffs = ext and (ext.buffs and ext:buffs() or ext._buffs_by_index)

    if not buffs then
        return
    end

    local wielded = nil

    for _, buff in pairs(buffs) do
        local family = _classify(_buff_name(buff))

        if family and KILL_FAMILIES[family] then
            local ctx = buff.template_context and buff:template_context()
            local data = buff.template_data and buff:template_data()

            if _is_wielded(ctx, data) then
                wielded = wielded or {}
                wielded[#wielded + 1] = { buff = buff, family = family, ctx = ctx }
            end
        end
    end

    if not wielded then
        return
    end

    local now = event_t or _now()
    local profile_name = damage_profile and damage_profile.name or nil
    local is_ranged = _is_ranged(attack_type, damage_profile)
    local is_elite = false

    if attacked_unit then
        local target_uda = ScriptUnit.has_extension(attacked_unit, "unit_data_system")
        local breed = target_uda and target_uda.breed and target_uda:breed()

        is_elite = breed and breed.tags and breed.tags.elite and true or false
    else
        Blessings._diag.unknown_target_kills = Blessings._diag.unknown_target_kills + 1
    end

    local status, corr_item = _correlate_hit(attacked_unit, profile_name, attack_type, now)
    local recorded_uncorrelated, recorded_ambiguous = false, false

    for i = 1, #wielded do
        local e = wielded[i]
        local eligible = false

        if status == "exact" then
            eligible = _item_matches(corr_item, e.ctx)
        elseif status == "ambiguous" then
            if not recorded_ambiguous then
                Blessings._diag.ambiguous_item_kills = Blessings._diag.ambiguous_item_kills + 1
                recorded_ambiguous = true
            end
        elseif is_ranged and (not profile_name or not NON_WEAPON_PROFILES[profile_name]) then
            eligible = true

            if not recorded_uncorrelated then
                Blessings._diag.uncorrelated_item_kills = Blessings._diag.uncorrelated_item_kills + 1
                recorded_uncorrelated = true
            end
        end

        if eligible then
            _eval_kill_blessing(e.family, e.buff, is_elite, is_critical_strike, is_ranged, hit_world_position, attacking_unit, false, now, group_id)
        end
    end
end

return Blessings
