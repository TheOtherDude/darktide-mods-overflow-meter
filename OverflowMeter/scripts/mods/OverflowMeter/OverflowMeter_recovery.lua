local Recovery = {}

Recovery.is_allowed = function (ctx, reason)
    local unit = ctx.unit

    if not unit or not HEALTH_ALIVE[unit] then
        return false
    end

    local toughness_extension = ScriptUnit.has_extension(unit, "toughness_system")

    if not toughness_extension then
        return false
    end

    return not toughness_extension:_toughness_regen_disabled(nil, nil, reason)
end

return Recovery
