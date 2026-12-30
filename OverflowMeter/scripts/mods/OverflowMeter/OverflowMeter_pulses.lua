--- Skitarii (Power Overflow) pulse tracking: discrete restores the bar cannot show while full.
-- Power Overflow only shares replenishes that land at full Toughness, where the replicated bar
-- cannot move, so discrete restores are inferred from client-side events: local attack reports
-- (melee kills, Servo-Core Recharge Engine weakspot kills, Flensing Protocols Elite and
-- Specialist kills, Voltaic Overcharge hits), weapon blessing procs and the Voltaic Emitter
-- ability. Each restore becomes a fraction of maximum Toughness and is queued for the HUD
-- element, which drains the queues every sample. `pending_fraction` holds restores that landed
-- at full and is shared as a one-sample pulse; `pending_burst_fraction` holds Voltaic
-- Overcharge's on-use restore at full and is shown as a flash; `pending_overflow` holds the
-- Toughness lost against the cap, at full or not, in Toughness points.
--
-- Explicit module loaded by `OverflowMeter.lua` and stored as `mod._pulses`. `on_proc_active`
-- and `on_attack_result` are called from the shared hooks in `OverflowMeter.lua`; the Voltaic
-- Emitter hook is registered here. `set_context` enables it for the local player's unit, and it
-- ignores every event while disabled.
-- module: OverflowMeter_pulses
-- alias: Pulses
-- author: LucLeto
local mod = get_mod("OverflowMeter")
local AttackSettings = require("scripts/settings/damage/attack_settings")
local Sources = mod._sources
local Recovery = mod._recovery
local Blessings = mod._blessings

local Managers = Managers
local ScriptUnit = ScriptUnit
local math_min = math.min

local ATTACK_RESULT_DIED = AttackSettings.attack_results.died
local ATTACK_TYPE_MELEE = AttackSettings.attack_types.melee
local COMBAT_ABILITY_TYPE = "combat_ability"
local DEFICIT_TRACK_TTL = 0.35

--- Pulse state: the pending queues, the local Skitarius' unit and extensions, and whether the
-- build has the talent behind each kill or hit pulse.
local Pulses = {
    enabled = false,
    pending_fraction = 0,
    pending_burst_fraction = 0,
    pending_points = 0,
    pending_burst_points = 0,
    pending_overflow = 0,
    unit = nil,
    buff_extension = nil,
    toughness_extension = nil,
    unit_data_extension = nil,
    has_weakspot_talent = false,
    has_dissector_talent = false,
    has_discharge_toughness_talent = false,
    _deficit_remaining = nil,
    _deficit_observed = nil,
    _deficit_bar_epoch = nil,
    _deficit_max_epoch = nil,
    _deficit_updated_t = 0,
}

-- ----------------------------------------------------------------------------
-- Context and queues
-- ----------------------------------------------------------------------------

--- Returns whether the build has the talent that grants a buff template.
-- ?tab: talent_extension local player's talent extension
-- string: buff_template_name buff template the talent grants
-- treturn: bool
local function _has_talent_buff(talent_extension, buff_template_name)
    if not talent_extension or not talent_extension.buff_template_tier then
        return false
    end

    local tier = talent_extension:buff_template_tier(buff_template_name)

    return tier ~= nil and tier ~= 0
end

local function _now()
    local time_manager = Managers and Managers.time

    if time_manager and time_manager.has_timer and time_manager:has_timer("gameplay") then
        return time_manager:time("gameplay")
    end

    return 0
end

local function _reset_deficit_tracker()
    Pulses._deficit_remaining = nil
    Pulses._deficit_observed = nil
    Pulses._deficit_bar_epoch = nil
    Pulses._deficit_max_epoch = nil
    Pulses._deficit_updated_t = 0
end

local _emit_blessing_pulse

--- Enables the module for the local player's unit and caches its extensions and talent flags.
-- param: unit local player unit
-- tab: buff_extension its buff extension
-- tab: toughness_extension its toughness extension
-- ?tab: talent_extension its talent extension
Pulses.set_context = function(unit, buff_extension, toughness_extension, talent_extension)
    local context_changed = not Pulses.enabled
        or unit ~= Pulses.unit
        or buff_extension ~= Pulses.buff_extension
        or toughness_extension ~= Pulses.toughness_extension

    Pulses.enabled = true
    Pulses.unit = unit
    Pulses.buff_extension = buff_extension
    Pulses.toughness_extension = toughness_extension
    Pulses.unit_data_extension = unit and ScriptUnit.has_extension(unit, "unit_data_system") or nil
    Pulses.has_weakspot_talent = _has_talent_buff(talent_extension, Sources.weakspot_talent_buff_name)
    Pulses.has_dissector_talent = _has_talent_buff(talent_extension, Sources.dissector_talent_buff_name)
    Pulses.has_discharge_toughness_talent = _has_talent_buff(talent_extension, Sources.discharge_toughness_talent_buff_name)

    if context_changed then
        _reset_deficit_tracker()
    end

    if Blessings then
        Blessings.set_context(unit, buff_extension, _emit_blessing_pulse)
    end
end

--- Disables the module and clears every queue, cached extension and talent flag.
Pulses.disable = function()
    Pulses.enabled = false
    Pulses.pending_fraction = 0
    Pulses.pending_burst_fraction = 0
    Pulses.pending_points = 0
    Pulses.pending_burst_points = 0
    Pulses.pending_overflow = 0
    Pulses.unit = nil
    Pulses.buff_extension = nil
    Pulses.toughness_extension = nil
    Pulses.unit_data_extension = nil
    Pulses.has_weakspot_talent = false
    Pulses.has_dissector_talent = false
    Pulses.has_discharge_toughness_talent = false
    _reset_deficit_tracker()

    if Blessings then
        Blessings.disable_if_owner(_emit_blessing_pulse)
    end
end

--- Returns and clears the restores that landed at full Toughness.
-- treturn: number fraction of maximum Toughness
Pulses.consume = function()
    local pending_fraction = Pulses.pending_fraction

    Pulses.pending_fraction = 0

    return pending_fraction
end

--- Returns and clears Voltaic Overcharge's on-use restores that landed at full Toughness.
-- treturn: number fraction of maximum Toughness
Pulses.consume_burst_fraction = function()
    local pending_burst_fraction = Pulses.pending_burst_fraction

    Pulses.pending_burst_fraction = 0

    return pending_burst_fraction
end

--- Returns and clears the restores that landed at full Toughness (as event-time points).
-- treturn: number Toughness points
Pulses.consume_points = function()
    local pending_points = Pulses.pending_points

    Pulses.pending_points = 0
    Pulses.pending_fraction = 0

    return pending_points
end

--- Returns and clears Voltaic Overcharge's full-bar on-use restores (as event-time points).
-- treturn: number Toughness points
Pulses.consume_burst_points = function()
    local pending_burst_points = Pulses.pending_burst_points

    Pulses.pending_burst_points = 0
    Pulses.pending_burst_fraction = 0

    return pending_burst_points
end

--- Returns and clears the Toughness lost against the cap.
-- treturn: number Toughness points
Pulses.consume_overflow = function()
    local pending_overflow = Pulses.pending_overflow

    Pulses.pending_overflow = 0

    return pending_overflow
end

-- ----------------------------------------------------------------------------
-- Pulse recording
-- ----------------------------------------------------------------------------

--- Returns the remaining unconsumed Toughness deficit before the replicated bar updates.
-- Re-seeds automatically whenever the observed deficit, bar/max epoch, or short TTL expires.
-- Sharing one remaining deficit across restores before the bar updates prevents double-discounting
-- the same deficit and preserves exact Power Overflow eligibility per individual restore.
local function _current_remaining_deficit()
    local toughness_extension = Pulses.toughness_extension

    if not toughness_extension then
        return 0, 0
    end

    local max_toughness = toughness_extension:max_toughness()
    local observed_deficit = toughness_extension:toughness_damage()
    local bar_epoch = mod._bar_epoch
    local max_epoch = mod._max_epoch
    local now = _now()

    if Pulses._deficit_remaining == nil
        or Pulses._deficit_observed ~= observed_deficit
        or Pulses._deficit_bar_epoch ~= bar_epoch
        or Pulses._deficit_max_epoch ~= max_epoch
        or (now - Pulses._deficit_updated_t) > DEFICIT_TRACK_TTL
    then
        Pulses._deficit_remaining = observed_deficit
        Pulses._deficit_observed = observed_deficit
        Pulses._deficit_bar_epoch = bar_epoch
        Pulses._deficit_max_epoch = max_epoch
    end

    Pulses._deficit_updated_t = now

    return Pulses._deficit_remaining, max_toughness
end

--- Consumes remaining deficit once for a restore, recording overflow and full-bar sharing.
-- number: fraction restore as a fraction of maximum Toughness
-- ?bool: as_burst queue a full-bar restore as a burst instead of a pulse
local function _record_restore(fraction, as_burst)
    local remaining_deficit, max_toughness = _current_remaining_deficit()

    if max_toughness <= 0 then
        return
    end

    local wanted = fraction * max_toughness
    local at_full_before = remaining_deficit <= 1e-6
    local excess = wanted - remaining_deficit

    if excess > 0 then
        Pulses.pending_overflow = Pulses.pending_overflow + excess
        Pulses._deficit_remaining = 0
    else
        Pulses._deficit_remaining = remaining_deficit - wanted
    end

    if at_full_before then
        if as_burst then
            Pulses.pending_burst_fraction = Pulses.pending_burst_fraction + fraction
            Pulses.pending_burst_points = Pulses.pending_burst_points + wanted
        else
            Pulses.pending_fraction = Pulses.pending_fraction + fraction
            Pulses.pending_points = Pulses.pending_points + wanted
        end
    end
end

--- Records a restore: its overflow always, and the restore itself when it lands at full.
-- ?number: fraction restore as a fraction of maximum Toughness; ignored unless positive
-- ?bool: apply_replenish_stat_buffs scale by `toughness_replenish_modifier` and
-- `toughness_replenish_multiplier`, as the game does for restores that use stat buffs
-- ?bool: as_burst queue a restore at full as a burst instead of a pulse
-- ?string: reason recovery reason checked against `prevent_toughness_replenish` rules
local function _add_pulse(fraction, apply_replenish_stat_buffs, as_burst, reason)
    if not fraction or fraction <= 0 or not Recovery.is_allowed(Pulses, reason) then
        return
    end

    if apply_replenish_stat_buffs then
        local buff_extension = Pulses.buff_extension
        local stat_buffs = buff_extension and buff_extension.stat_buffs and buff_extension:stat_buffs()

        if stat_buffs then
            fraction = fraction * (stat_buffs.toughness_replenish_modifier or 1) * (stat_buffs.toughness_replenish_multiplier or 1)
        end
    end

    _record_restore(fraction, as_burst)
end

_emit_blessing_pulse = function(ev)
    _add_pulse(ev.fraction, ev.apply_stat_buffs, false, nil)
end

--- Records the base melee-kill restore, scaled the way the game's toughness template does.
-- The melee replenish bonus (Slaughter Protocol) adds to the replenish modifier, and the
-- replenish multiplier applies on top.
local function _add_melee_kill_pulse()
    if not Recovery.is_allowed(Pulses, nil) then
        return
    end

    local fraction = Sources.melee_kill_base_fraction
    local buff_extension = Pulses.buff_extension
    local stat_buffs = buff_extension and buff_extension.stat_buffs and buff_extension:stat_buffs()

    if stat_buffs then
        fraction = fraction * ((stat_buffs.toughness_melee_replenish or 1) + (stat_buffs.toughness_replenish_modifier or 1) - 1) * (stat_buffs.toughness_replenish_multiplier or 1)
    end

    if fraction > 0 then
        _record_restore(fraction, false)
    end
end

-- ----------------------------------------------------------------------------
-- Events
-- ----------------------------------------------------------------------------

--- Delegates Momentum weapon blessing procs to the shared blessing tracker.
-- All other weapon Toughness blessings use `add_proc_event` + client kill correlation.
-- tab: buff_extension buff extension whose proc became active
-- ?int: index index of the buff instance
Pulses.on_proc_active = function(buff_extension, index)
    if not Pulses.enabled or buff_extension ~= Pulses.buff_extension then
        return
    end

    if Blessings then
        Blessings.on_proc_active(buff_extension, index)
    end
end

--- Records the restores triggered by one of the local player's attack reports.
-- Any Voltaic Overcharge explosion hit restores 1 %. A kill adds the base melee restore for melee
-- kills, Servo-Core Recharge Engine for weakspot kills and Flensing Protocols for Elite and
-- Specialist kills. The arguments are those of `AttackReportManager.add_attack_result`.
-- ?tab: damage_profile damage profile of the attack
-- param: attacked_unit unit that was hit
-- param: attacking_unit unit that attacked; only the local player's attacks count
-- bool: hit_weakspot whether a weakspot was hit
-- string: attack_result `died` for a kill
-- string: attack_type such as `melee` or `ranged`
Pulses.on_attack_result = function(damage_profile, attacked_unit, attacking_unit, attack_direction, hit_world_position, hit_weakspot, damage, attack_result, attack_type, damage_efficiency, is_critical_strike)
    if not Pulses.enabled or attacking_unit ~= Pulses.unit then
        return
    end

    if Pulses.has_discharge_toughness_talent and damage_profile and damage_profile.name == Sources.discharge_damage_profile_name then
        _add_pulse(Sources.discharge_hit_fraction, true, false, "ability_shout")
    end

    if attack_result ~= ATTACK_RESULT_DIED then
        return
    end

    if attack_type == ATTACK_TYPE_MELEE then
        _add_melee_kill_pulse()
    end

    if hit_weakspot and Pulses.has_weakspot_talent then
        _add_pulse(Sources.weakspot_kill_fraction, true, false, "cryptic_talent")
    end

    if Pulses.has_dissector_talent and attacked_unit then
        local unit_data_extension = ScriptUnit.has_extension(attacked_unit, "unit_data_system")
        local breed = unit_data_extension and unit_data_extension.breed and unit_data_extension:breed()
        local tags = breed and breed.tags

        if tags and (tags.elite or tags.special) then
            _add_pulse(Sources.dissector_kill_fraction, true, false, "cryptic_talent")
        end
    end

    if Blessings then
        Blessings.on_kill_attack_report(damage_profile, attacked_unit, attacking_unit, hit_world_position, attack_type, is_critical_strike, nil, nil)
    end
end

--- Returns how many combat ability charges a Voltaic Emitter use counts as, the way the game does.
-- The Mortis Trials full-charge keyword makes every use count as the maximum. Otherwise it is the
-- cost `ActionAbilityBase.start` consumed, falling back to the ability extension's last count and
-- then 1, capped at the maximum.
-- tab: action the `ActionCrypticDischarge` instance
-- treturn: number charges, 1 to the maximum
local function _discharge_charges(action)
    local max_charges = Sources.discharge_max_charges
    local buff_extension = action._buff_extension

    if buff_extension and buff_extension.has_keyword and buff_extension:has_keyword(Sources.discharge_full_charges_keyword) then
        return max_charges
    end

    local charges = action._ability_cost_at_start

    if type(charges) ~= "number" or charges < 1 then
        local ability_extension = action._ability_extension

        charges = ability_extension and ability_extension.ability_charges_used_on_activation and ability_extension:ability_charges_used_on_activation(COMBAT_ABILITY_TYPE)
    end

    if type(charges) ~= "number" or charges < 1 then
        return 1
    end

    return math_min(charges, max_charges)
end

local function _is_resimulating(action)
    local unit_data_extension = action and action._unit_data_extension or Pulses.unit_data_extension

    return unit_data_extension and unit_data_extension.is_resimulating and true or false
end

-- Voltaic Emitter use. With Voltaic Overcharge it restores 25 % per charge spent, queued as a
-- burst. The hook runs after `ActionAbilityBase.start` has consumed the charges.
if CLASS and CLASS.ActionCrypticDischarge then
    mod:hook_safe(CLASS.ActionCrypticDischarge, "start", function(self, action_settings, t, time_scale, action_start_params)
        if not Pulses.enabled or self._player_unit ~= Pulses.unit or _is_resimulating(self) then
            return
        end

        local talent_extension = self._talent_extension

        if talent_extension and talent_extension.has_special_rule and talent_extension:has_special_rule(Sources.discharge_restore_special_rule) then
            _add_pulse(Sources.discharge_use_fraction * _discharge_charges(self), true, true, "ability_shout")
        end
    end)
end

return Pulses
