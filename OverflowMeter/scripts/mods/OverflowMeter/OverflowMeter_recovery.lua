local BuffSettings = require("scripts/settings/buff/buff_settings")
local PlayerUnitStatus = require("scripts/utilities/attack/player_unit_status")

local buff_keywords = BuffSettings.keywords

-- These are local to PlayerUnitToughnessExtension and are not exported. Keep them
-- synchronized with the game's _toughness_regen_disabled implementation.
local ABILITIES_ALLOW_RECOVERY_REASONS = {
    ability_shout = true,
    ability_stance = true,
    adamant_buff_drone = true,
    adamant_charge = true,
    bull_rush_toughness_talent = true,
    cryptic_precision_stance = true,
    dauntless_banner = true,
    dauntless_whip = true,
    lunging = true,
    ogryn_ranged_stance_reload = true,
    ogryn_ranged_stance_shoot = true,
    ogryn_taunt_restore_toughness = true,
    ogryn_taunt_restore_toughness_over_time = true,
    overcharge_stance = true,
    psyker_sphere = true,
    veteran_ranged_stance = true,
    zealot_channel = true,
    zealot_stealth = true,
}

local COMBAT_ABILITIES_ALLOWED_RECOVERY_REASONS = {
    ability_shout = true,
    ability_stance = true,
    adamant_buff_drone = true,
    adamant_charge = true,
    bull_rush_toughness_talent = true,
    cryptic_precision_stance = true,
    dauntless_banner = true,
    dauntless_whip = true,
    lunging = true,
    ogryn_ranged_stance_reload = true,
    ogryn_taunt_restore_toughness = true,
    ogryn_taunt_restore_toughness_over_time = true,
    overcharge_stance = true,
    psyker_sphere = true,
    veteran_ranged_stance = true,
    zealot_channel = true,
    zealot_stealth = true,
}

local Recovery = {}

Recovery.is_allowed = function (ctx, reason)
    local unit = ctx.unit

    if not unit or not HEALTH_ALIVE[unit] then
        return false
    end

    local unit_data_extension = ScriptUnit.has_extension(unit, "unit_data_system")

    if unit_data_extension then
        local character_state_component = unit_data_extension:read_component("character_state")
        local assisted_state_input_component = unit_data_extension:read_component("assisted_state_input")
        local force_assist = assisted_state_input_component and assisted_state_input_component.force_assist

        if character_state_component and PlayerUnitStatus.is_knocked_down(character_state_component) and not force_assist then
            return false
        end
    end

    local buff_extension = ctx.buff_extension

    if not buff_extension or not buff_extension.has_keyword then
        return true
    end

    if buff_extension:has_keyword(buff_keywords.prevent_toughness_replenish) then
        return false
    end

    if buff_extension:has_keyword(buff_keywords.prevent_toughness_replenish_except_all_combat_abilities)
        and not COMBAT_ABILITIES_ALLOWED_RECOVERY_REASONS[reason]
    then
        return false
    end

    if buff_extension:has_keyword(buff_keywords.prevent_toughness_replenish_except_abilities)
        and not ABILITIES_ALLOW_RECOVERY_REASONS[reason]
    then
        return false
    end

    return true
end

return Recovery
