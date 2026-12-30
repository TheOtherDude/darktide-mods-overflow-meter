local ArchetypeToughnessTemplates = require("scripts/settings/toughness/archetype_toughness_templates")
local SpecialRulesSettings = require("scripts/settings/ability/special_rules_settings")
local TalentSettings = require("scripts/settings/talent/talent_settings")

local special_rules = SpecialRulesSettings.special_rules or {}
local dauntless_settings = TalentSettings.dauntless or {}

local sharing_settings = dauntless_settings.dauntless_passive_toughness_sharing or {}
local share_fraction = sharing_settings.shared_percent or 0.25

local dauntless_toughness_template = ArchetypeToughnessTemplates.dauntless
local dauntless_recovery_percentages = dauntless_toughness_template and dauntless_toughness_template.recovery_percentages
local melee_kill_base_fraction = dauntless_recovery_percentages and dauntless_recovery_percentages.melee_kill or 0.05

local ranged_ot_settings = dauntless_settings.dauntless_passive_ranged_kills_restore_toughness_over_time or {}
local ranged_ot_duration = ranged_ot_settings.active_duration or 3
local ranged_ot_total = ranged_ot_settings.percent_toughness_regen_over_time or 0.15
local ranged_ot_rate = ranged_ot_duration > 0 and (ranged_ot_total / ranged_ot_duration) or 0.05

local dodge_ot_settings = dauntless_settings.dauntless_passive_dodge_toughness or {}
local dodge_ot_duration = dodge_ot_settings.active_duration or 3
local dodge_ot_total = dodge_ot_settings.percent_toughness_regen_over_time or 0.1
local dodge_ot_rate = dodge_ot_duration > 0 and (dodge_ot_total / dodge_ot_duration) or (0.1 / 3)

local sanctification_dt_settings = dauntless_settings.dauntless_passive_sanctification_toughness_damage_taken or {}
local sanctification_dt_duration = sanctification_dt_settings.duration or 5
local sanctification_dt_total = sanctification_dt_settings.percent_toughness_regen_over_time or 0.15
local sanctification_dt_rate = sanctification_dt_duration > 0 and (sanctification_dt_total / sanctification_dt_duration) or 0.03

local spent_stamina_settings = dauntless_settings.dauntless_passive_spent_stamina_replenish_toughness or {}
local spent_stamina_duration = spent_stamina_settings.duration or 3
local spent_stamina_total = spent_stamina_settings.toughness or 0.1
local spent_stamina_rate = spent_stamina_duration > 0 and (spent_stamina_total / spent_stamina_duration) or (0.1 / 3)

local hardened_warrior_settings = dauntless_settings.dauntless_passive_toughness_and_tdr or {}
local hardened_warrior_duration = hardened_warrior_settings.toughness_regen_duration or 5
local hardened_warrior_total = hardened_warrior_settings.toughness_regen_on_proc or 0.15
local hardened_warrior_rate = hardened_warrior_duration > 0 and (hardened_warrior_total / hardened_warrior_duration) or 0.03

local toughness_share_settings = dauntless_settings.dauntless_passive_toughness_share or {}
local toughness_share_fraction_per_ally = toughness_share_settings.toughness or 0.01
local toughness_share_interval = toughness_share_settings.interval or 1

local sanctification_aura_settings = dauntless_settings.dauntless_passive_sanctification_toughness or {}
local sanctification_aura_per_enemy = sanctification_aura_settings.toughness_per_enemy or 0.015
local sanctification_aura_max = sanctification_aura_settings.max_toughness or 0.075
local sanctification_aura_range = sanctification_aura_settings.range or 12.5

local weakspot_settings = dauntless_settings.dauntless_passive_weakspot_toughness or {}
local weakspot_fraction = weakspot_settings.toughness_replenish_percent or 0.05

local block_settings = dauntless_settings.dauntless_passive_stacking_block_cost_reduction or {}
local block_fraction = block_settings.toughness_replenish_percent_on_block or 0.05

local on_hit_settings = dauntless_settings.dauntless_passive_toughness_on_hit or {}
local on_hit_initial_fraction = on_hit_settings.toughness_percent_to_restore or 0.04
local on_hit_decay_fraction = on_hit_settings.toughness_percent_lost_per_extra_target or 0.01

local keystones = dauntless_settings.keystones or {}
local radiance_settings = keystones.radiance and keystones.radiance.stamina_toughness_on_kill or {}
local radiance_owner_fraction = radiance_settings.toughness_regen_owner or 0.05

local auto_chastise_settings = keystones.auto_chastise and keystones.auto_chastise.toughness or {}
local auto_chastise_needed_stacks = auto_chastise_settings.target_stack_count or 8
local auto_chastise_fraction = auto_chastise_settings.toughness_percent_per_kill or 0.05

local abilities = dauntless_settings.abilities or {}
local whip_settings = abilities.whip_replenish_toughness or {}
local whip_fraction_per_hit = whip_settings.toughness_percent_per_hit or 0.05
local whip_max_fraction = whip_settings.max_toughness_percent or 0.25
local whip_max_hits = whip_fraction_per_hit > 0 and math.floor(whip_max_fraction / whip_fraction_per_hit + 0.5) or 5

local RANGED_OT_BUFF_NAME = "dauntless_passive_ranged_kills_restore_toughness_over_time"
local DODGE_OT_BUFF_NAME = "dauntless_passive_dodge_toughness"
local SANCTIFICATION_DT_BUFF_NAME = "dauntless_passive_sanctification_toughness_damage_taken"
local SPENT_STAMINA_TALENT_BUFF_NAME = "dauntless_passive_spent_stamina_replenish_toughness"
local SPENT_STAMINA_ACTIVE_BUFF_NAME = "dauntless_passive_spent_stamina_replenish_toughness_buff"
local HARDENED_WARRIOR_BUFF_NAME = "dauntless_passive_toughness_and_tdr"
local TOUGHNESS_SHARE_BUFF_NAME = "dauntless_passive_toughness_share"
local SANCTIFICATION_AURA_BUFF_NAME = "dauntless_passive_sanctification_toughness"
local WEAKSPOT_BUFF_NAME = "dauntless_passive_weakspot_toughness"
local BLOCK_BUFF_NAME = "dauntless_passive_stacking_block_cost_reduction"
local ON_HIT_BUFF_NAME = "dauntless_passive_toughness_on_hit"
local RADIANCE_KILL_BUFF_NAME = "dauntless_keystone_radiance_stamina_toughness_on_kill"
local AUTO_CHASTISE_STACK_BUFF_NAME = "dauntless_keystone_auto_chastise_stack"
local AUTO_CHASTISE_TOUGHNESS_RULE = special_rules.dauntless_keystone_auto_chastise_restores_toughness_on_kill
    or "dauntless_keystone_auto_chastise_restores_toughness_on_kill"
local WHIP_TOUGHNESS_RULE = special_rules.dauntless_ability_whip_replenish_toughness
    or "dauntless_ability_whip_replenish_toughness"

local WHIP_DAMAGE_PROFILES = {
    dauntless_whip = true,
    dauntless_whip_flay = true,
}

-- Momentum blessings: use override_data.buff_data.replenish_percentage with ignore_stat_buffs = false.
-- Never fall back to the generic 0.5 base template default.
local MULTI_HIT_TOUGHNESS_TEMPLATES = {
    weapon_trait_bespoke_chainsword_2h_p1_toughness_recovery_on_multiple_hits = true,
    weapon_trait_bespoke_chainsword_2h_p2_toughness_recovery_on_multiple_hits = true,
    weapon_trait_bespoke_maul_2h_p1_toughness_recovery_on_multiple_hits = true,
}

-- Fixed-percentage weapon blessings: use toughness_fixed_percentage with ignore_stat_buffs = true.
-- Excluded: weapon_trait_bespoke_maul_2h_p1_toughness_on_hit_based_on_charge_time (procs on windup/wield/sweep).
local WEAPON_TOUGHNESS_PROC_TEMPLATES = {
    -- Close-range kills (active_duration = 2 -> sends RPC)
    weapon_trait_bespoke_crossbow_p1_toughness_on_close_range_kills = true,
    weapon_trait_bespoke_meltagun_p1_toughness_on_close_range_kills = true,
    weapon_trait_bespoke_shotgun_p3_toughness_on_close_range_kills = true,
    -- Continuous fire (host/solo RPC parity)
    weapon_trait_bespoke_autogun_p2_toughness_on_continuous_fire = true,
    weapon_trait_bespoke_autopistol_p1_toughness_on_continuous_fire = true,
    weapon_trait_bespoke_flamer_p1_toughness_on_continuous_fire = true,
    weapon_trait_bespoke_flamer_pistol_p1_toughness_on_continuous_fire = true,
    weapon_trait_bespoke_shotgun_p3_toughness_on_continuous_fire = true,
    -- Elite kills (host/solo RPC parity; wielded-only fallback deferred due to on_item_match)
    weapon_trait_bespoke_crossbow_p1_toughness_on_elite_kills = true,
    weapon_trait_bespoke_meltagun_p1_toughness_on_elite_kills = true,
    weapon_trait_bespoke_shotgun_p3_toughness_on_elite_kills = true,
    weapon_trait_bespoke_stubrevolver_p1_toughness_on_elite_kills = true,
    -- Chained melee attacks (host/solo RPC parity)
    weapon_trait_bespoke_combatsword_shield_p1_toughness_recovery_on_chained_attacks = true,
}

local CONTINUOUS_FIRE_TEMPLATES = {
    weapon_trait_bespoke_autogun_p2_toughness_on_continuous_fire = true,
    weapon_trait_bespoke_autopistol_p1_toughness_on_continuous_fire = true,
    weapon_trait_bespoke_flamer_p1_toughness_on_continuous_fire = true,
    weapon_trait_bespoke_flamer_pistol_p1_toughness_on_continuous_fire = true,
    weapon_trait_bespoke_shotgun_p3_toughness_on_continuous_fire = true,
}

local function _has_talent_buff(talent_extension, buff_template_name)
    if not talent_extension or not talent_extension.buff_template_tier then
        return false
    end

    local tier = talent_extension:buff_template_tier(buff_template_name)

    return tier ~= nil and tier ~= 0
end

local adapters = {
    {
        name = "ranged_kills_over_time",
        is_available = function (ctx)
            return _has_talent_buff(ctx.talent_extension, RANGED_OT_BUFF_NAME)
        end,
        max_rate = function ()
            return ranged_ot_rate
        end,
    },
    {
        name = "dodge_toughness",
        is_available = function (ctx)
            return _has_talent_buff(ctx.talent_extension, DODGE_OT_BUFF_NAME)
        end,
        max_rate = function ()
            return dodge_ot_rate
        end,
    },
    {
        name = "sanctification_damage_taken",
        is_available = function (ctx)
            return _has_talent_buff(ctx.talent_extension, SANCTIFICATION_DT_BUFF_NAME)
        end,
        max_rate = function ()
            return sanctification_dt_rate
        end,
    },
    {
        name = "spent_stamina_toughness",
        is_available = function (ctx)
            return _has_talent_buff(ctx.talent_extension, SPENT_STAMINA_TALENT_BUFF_NAME)
        end,
        max_rate = function ()
            return spent_stamina_rate
        end,
    },
    {
        name = "hardened_warrior",
        is_available = function (ctx)
            return _has_talent_buff(ctx.talent_extension, HARDENED_WARRIOR_BUFF_NAME)
        end,
        max_rate = function ()
            return hardened_warrior_rate
        end,
    },
    {
        name = "toughness_share_aura",
        is_available = function (ctx)
            return _has_talent_buff(ctx.talent_extension, TOUGHNESS_SHARE_BUFF_NAME)
        end,
        max_rate = function ()
            return toughness_share_interval > 0 and (toughness_share_fraction_per_ally * 3 / toughness_share_interval) or 0.03
        end,
    },
    {
        name = "sanctification_toughness",
        is_available = function (ctx)
            return _has_talent_buff(ctx.talent_extension, SANCTIFICATION_AURA_BUFF_NAME)
        end,
        max_rate = function ()
            return sanctification_aura_max
        end,
    },
}

local function _available_max_fraction(ctx)
    local total = 0

    for i = 1, #adapters do
        local adapter = adapters[i]

        if adapter.is_available and adapter.is_available(ctx) then
            total = total + adapter.max_rate(ctx)
        end
    end

    return total
end

return {
    continuous_when_full = false,
    has_inactive_state = false,

    share_fraction = share_fraction,
    adapters = adapters,
    available_max_fraction = _available_max_fraction,

    multi_hit_toughness_templates = MULTI_HIT_TOUGHNESS_TEMPLATES,
    weapon_toughness_proc_templates = WEAPON_TOUGHNESS_PROC_TEMPLATES,
    continuous_fire_templates = CONTINUOUS_FIRE_TEMPLATES,
    max_continuous_fire_steps = 5,

    melee_kill_base_fraction = melee_kill_base_fraction,

    ranged_ot_buff_name = RANGED_OT_BUFF_NAME,
    ranged_ot_rate = ranged_ot_rate,
    dodge_ot_buff_name = DODGE_OT_BUFF_NAME,
    dodge_ot_rate = dodge_ot_rate,
    sanctification_dt_buff_name = SANCTIFICATION_DT_BUFF_NAME,
    sanctification_dt_rate = sanctification_dt_rate,
    spent_stamina_talent_buff_name = SPENT_STAMINA_TALENT_BUFF_NAME,
    spent_stamina_active_buff_name = SPENT_STAMINA_ACTIVE_BUFF_NAME,
    spent_stamina_rate = spent_stamina_rate,
    hardened_warrior_buff_name = HARDENED_WARRIOR_BUFF_NAME,
    hardened_warrior_rate = hardened_warrior_rate,

    toughness_share_buff_name = TOUGHNESS_SHARE_BUFF_NAME,
    toughness_share_fraction_per_ally = toughness_share_fraction_per_ally,

    sanctification_aura_buff_name = SANCTIFICATION_AURA_BUFF_NAME,
    sanctification_aura_per_enemy = sanctification_aura_per_enemy,
    sanctification_aura_max = sanctification_aura_max,
    sanctification_aura_range = sanctification_aura_range,
    sanctification_aura_max_enemies = sanctification_aura_per_enemy > 0
        and math.ceil(sanctification_aura_max / sanctification_aura_per_enemy - 0.0001)
        or 5,

    weakspot_buff_name = WEAKSPOT_BUFF_NAME,
    weakspot_fraction = weakspot_fraction,
    block_buff_name = BLOCK_BUFF_NAME,
    block_fraction = block_fraction,

    on_hit_buff_name = ON_HIT_BUFF_NAME,
    on_hit_initial_fraction = on_hit_initial_fraction,
    on_hit_decay_fraction = on_hit_decay_fraction,

    radiance_kill_buff_name = RADIANCE_KILL_BUFF_NAME,
    radiance_owner_fraction = radiance_owner_fraction,

    auto_chastise_toughness_rule = AUTO_CHASTISE_TOUGHNESS_RULE,
    auto_chastise_stack_buff_name = AUTO_CHASTISE_STACK_BUFF_NAME,
    auto_chastise_needed_stacks = auto_chastise_needed_stacks,
    auto_chastise_fraction = auto_chastise_fraction,

    whip_toughness_rule = WHIP_TOUGHNESS_RULE,
    whip_damage_profiles = WHIP_DAMAGE_PROFILES,
    whip_fraction_per_hit = whip_fraction_per_hit,
    whip_max_hits = whip_max_hits,
    whip_late_window = 0.35,
}
