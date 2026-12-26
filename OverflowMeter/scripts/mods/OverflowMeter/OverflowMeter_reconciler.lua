local math_abs = math.abs
local math_huge = math.huge
local math_max = math.max
local math_min = math.min

local SKEW_WINDOW = 0.10
local FILL_HISTORY_MAX_AGE = 1.25
local ATTEMPT_HISTORY_MAX_AGE = 1.25
local MAX_HISTORY = 64
local DIAG_RING_CAPACITY = 64

local Reconciler = {}

Reconciler.__index = Reconciler
Reconciler.SKEW_WINDOW = SKEW_WINDOW

Reconciler.new = function ()
    local self = setmetatable({}, Reconciler)

    self._recent_fills = {}
    self._unmatched_attempts = {}
    self._diag_ring = {}
    self._diag_index = 0
    self._diag_count = 0
    self._ambiguous_matches = 0
    self:reset()

    return self
end

local function _clear_array(t)
    for i = #t, 1, -1 do
        t[i] = nil
    end
end

Reconciler.reset = function (self)
    _clear_array(self._recent_fills)
    _clear_array(self._unmatched_attempts)
end

Reconciler.reset_diagnostics = function (self)
    _clear_array(self._diag_ring)
    self._diag_index = 0
    self._diag_count = 0
    self._ambiguous_matches = 0
end

Reconciler.diagnostics = function (self)
    return {
        ambiguous_matches = self._ambiguous_matches,
        ring_count = self._diag_count,
        ring = self._diag_ring,
    }
end

local function _record_diag(self, entry)
    local index = self._diag_index % DIAG_RING_CAPACITY + 1

    self._diag_ring[index] = entry
    self._diag_index = index

    if self._diag_count < DIAG_RING_CAPACITY then
        self._diag_count = self._diag_count + 1
    end
end

local function _prune_history(list, now, max_age)
    local write_idx = 1

    for i = 1, #list do
        local entry = list[i]

        if entry.amount > 1e-09 and (now - entry.t) <= max_age then
            list[write_idx] = entry
            write_idx = write_idx + 1
        end
    end

    for i = write_idx, #list do
        list[i] = nil
    end
end

local function _push_history(list, amount, entry_t, max_epoch, max_toughness)
    if amount <= 1e-09 or not entry_t then
        return
    end

    if #list >= MAX_HISTORY then
        table.remove(list, 1)
    end

    list[#list + 1] = {
        amount = amount,
        t = entry_t,
        max_epoch = max_epoch,
        max_toughness = max_toughness,
    }
end

local function _same_max_period(a_epoch, a_max, b_epoch, b_max)
    if a_epoch ~= nil and b_epoch ~= nil and a_epoch ~= b_epoch then
        return false
    end

    if a_max ~= nil and b_max ~= nil and math_abs(a_max - b_max) > 1e-05 then
        return false
    end

    return true
end

-- Reconciles per-frame observed Toughness gains with discrete and continuous
-- attempted recovery for always-share talents (Veteran Born Leader, Sister Shared Boon).
--
-- observed_gains:  optional array of { amount = number, t = number, allies = number, post_full = boolean|nil, max_epoch = number|nil, max_toughness = number|nil }
-- discrete_events: optional array of { points = number, t = number, source = string, allies = number, deficit = number|nil, is_full = boolean|nil, group_id = number|nil, bar_epoch = number|nil, max_epoch = number|nil, max_toughness = number|nil }
-- continuous_points: number or { points = number, full_points = number, with_ally = number|nil, ally_sum = number|nil }
-- Returns: replenished, overflowed, shareable, unexplained_fill, shareable_with_ally, shareable_ally_sum
Reconciler.sample = function (self, now, prev_deficit, curr_deficit, max_changed, is_full, observed_gains, peak_deficit, discrete_events, continuous_points, current_allies)
    local fills = self._recent_fills
    local unmatched_attempts = self._unmatched_attempts
    local default_allies = current_allies or 0
    local net_gains = {}

    if prev_deficit == nil then
        self:reset()
    else
        if observed_gains and #observed_gains > 0 then
            for i = 1, #observed_gains do
                local g = observed_gains[i]

                if g.amount and g.amount > 1e-09 then
                    net_gains[#net_gains + 1] = {
                        amount = g.amount,
                        t = g.t or now,
                        allies = g.allies ~= nil and g.allies or default_allies,
                        post_full = g.post_full and true or false,
                        max_epoch = g.max_epoch,
                        max_toughness = g.max_toughness,
                    }
                end
            end
        elseif not max_changed and curr_deficit ~= nil and prev_deficit > curr_deficit then
            net_gains[1] = {
                amount = prev_deficit - curr_deficit,
                t = now,
                allies = default_allies,
            }
        end
    end

    -- Step 1: Match earlier non-full unmatched attempts against each individual
    -- observed gain within the same maximum-Toughness period and skew window.
    local matched_prev_attempt = 0

    for i = 1, #net_gains do
        local gain = net_gains[i]

        for j = 1, #unmatched_attempts do
            local att = unmatched_attempts[j]

            if att.amount > 1e-09
                and _same_max_period(gain.max_epoch, gain.max_toughness, att.max_epoch, att.max_toughness)
                and gain.t >= att.t - 0.02
                and (gain.t - att.t) <= SKEW_WINDOW
            then
                local matched = math_min(gain.amount, att.amount)

                gain.amount = gain.amount - matched
                att.amount = att.amount - matched
                matched_prev_attempt = matched_prev_attempt + matched

                if gain.amount <= 1e-09 then
                    gain.amount = 0
                    break
                end
            end
        end
    end

    local total_net_gain = 0

    for i = 1, #net_gains do
        total_net_gain = total_net_gain + net_gains[i].amount
    end

    -- Step 2: Match eligible late discrete reports against previous unexplained fills
    -- BEFORE branching on is_full, preserving each event's own timestamp and ally count.
    local eff_events = {}
    local matched_late_total = 0
    local first_source = nil

    if discrete_events then
        for i = 1, #discrete_events do
            local ev = discrete_events[i]
            local pts = ev.points or 0

            if pts > 0 then
                if not first_source and ev.source then
                    first_source = ev.source
                end

                local ev_t = ev.t or now

                if #fills > 0 then
                    for j = #fills, 1, -1 do
                        local fill = fills[j]

                        if fill.amount > 1e-09
                            and _same_max_period(ev.max_epoch, ev.max_toughness, fill.max_epoch, fill.max_toughness)
                            and math_abs(ev_t - fill.t) <= SKEW_WINDOW
                        then
                            local matched = math_min(pts, fill.amount)

                            fill.amount = fill.amount - matched
                            pts = pts - matched
                            matched_late_total = matched_late_total + matched

                            if matched > 0 then
                                self._ambiguous_matches = self._ambiguous_matches + 1
                            end

                            if pts <= 1e-09 then
                                pts = 0
                                break
                            end
                        end
                    end
                end

                if pts > 0 then
                    eff_events[#eff_events + 1] = {
                        amount = pts,
                        t = ev_t,
                        allies = ev.allies ~= nil and ev.allies or default_allies,
                        source = ev.source,
                        deficit = ev.deficit,
                        is_full = ev.is_full,
                        group_id = ev.group_id,
                        bar_epoch = ev.bar_epoch,
                        max_epoch = ev.max_epoch,
                        max_toughness = ev.max_toughness,
                    }
                end
            end
        end
    end

    -- Step 3: Allocate effective discrete events, then continuous points, against
    -- remaining net_gains and headroom, preserving per-event ally counts.
    local replenished = 0
    local overflowed = 0
    local shareable_with_ally = 0
    local shareable_ally_sum = 0

    local rem_headroom = 0

    if not is_full then
        local fill_cap = (not max_changed and prev_deficit ~= nil)
            and math_max(prev_deficit, curr_deficit or 0, peak_deficit or 0)
            or math_huge

        rem_headroom = math_max(0, fill_cap - total_net_gain)
    end

    local function _consume_from_gains(pts, ev_t, ev_max_epoch, ev_max_toughness)
        local consumed = 0
        local hit_full = false

        -- Discrete events only match observed gains within the skew window and
        -- the same maximum-Toughness period so an unrelated earlier gain cannot
        -- absorb a later full-bar event across a max change.
        if ev_t then
            for j = 1, #net_gains do
                local gain = net_gains[j]

                if _same_max_period(gain.max_epoch, gain.max_toughness, ev_max_epoch, ev_max_toughness)
                    and math_abs(gain.t - ev_t) <= SKEW_WINDOW
                then
                    if gain.amount > 1e-09 then
                        local take = math_min(pts - consumed, gain.amount)

                        gain.amount = gain.amount - take
                        consumed = consumed + take

                        if gain.post_full and gain.amount <= 1e-09 then
                            hit_full = true
                        end

                        if consumed >= pts - 1e-09 then
                            return pts, hit_full
                        end
                    elseif gain.post_full and gain.t >= ev_t then
                        -- An observed fill at or after this event already reached full
                        -- Toughness and was consumed by concurrent attempts; any
                        -- remainder from this event overflowed before later damage.
                        hit_full = true
                    end
                end
            end

            return consumed, hit_full
        end

        -- Continuous recovery spans the sample, so it can consume remaining same-sample gains.
        for j = 1, #net_gains do
            local gain = net_gains[j]

            if gain.amount > 1e-09 then
                local take = math_min(pts - consumed, gain.amount)

                gain.amount = gain.amount - take
                consumed = consumed + take

                if gain.post_full and gain.amount <= 1e-09 then
                    hit_full = true
                end

                if consumed >= pts - 1e-09 then
                    return pts, hit_full
                end
            end
        end

        return consumed, hit_full
    end

    local function _credit_allies(pts, allies)
        if pts > 0 and allies > 0 then
            shareable_with_ally = shareable_with_ally + pts
            shareable_ally_sum = shareable_ally_sum + pts * allies
        end
    end

    local group_states = {}
    local epoch_states = {}

    for i = 1, #eff_events do
        local ev = eff_events[i]
        local pts = ev.amount
        local gstate = nil

        if ev.bar_epoch ~= nil and ev.deficit ~= nil then
            local existing = epoch_states[ev.bar_epoch]

            if existing and math_abs(existing.initial_deficit - ev.deficit) <= 1e-05 then
                gstate = existing
            else
                gstate = {
                    initial_deficit = ev.deficit,
                    remaining_deficit = ev.deficit,
                    hit_full = ev.is_full and true or false,
                }
                epoch_states[ev.bar_epoch] = gstate
            end
        elseif ev.group_id ~= nil then
            gstate = group_states[ev.group_id]

            if not gstate then
                gstate = {
                    initial_deficit = ev.deficit,
                    remaining_deficit = ev.deficit,
                    hit_full = ev.is_full and true or false,
                }
                group_states[ev.group_id] = gstate
            end
        end

        local matched_gain, hit_full = _consume_from_gains(pts, ev.t, ev.max_epoch, ev.max_toughness)
        local rem = pts - matched_gain

        replenished = replenished + matched_gain

        if gstate then
            if hit_full then
                gstate.hit_full = true
            end

            if gstate.remaining_deficit ~= nil then
                gstate.remaining_deficit = math_max(0, gstate.remaining_deficit - matched_gain)
            end
        end

        if rem > 1e-09 then
            if is_full or ev.is_full or hit_full or (gstate and gstate.hit_full) then
                overflowed = overflowed + rem
            else
                local ev_cap

                if gstate and gstate.remaining_deficit ~= nil then
                    ev_cap = gstate.remaining_deficit
                elseif ev.deficit ~= nil then
                    ev_cap = math_max(0, ev.deficit - matched_gain)
                else
                    ev_cap = rem_headroom
                end

                local extra_rep = math_min(rem, rem_headroom, ev_cap)
                local extra_ov = rem - extra_rep

                rem_headroom = rem_headroom - extra_rep
                replenished = replenished + extra_rep
                overflowed = overflowed + extra_ov

                if gstate and gstate.remaining_deficit ~= nil then
                    gstate.remaining_deficit = math_max(0, gstate.remaining_deficit - extra_rep)
                end

                if extra_rep > 1e-09 then
                    _push_history(unmatched_attempts, extra_rep, ev.t, ev.max_epoch, ev.max_toughness)
                end
            end
        end

        _credit_allies(pts, ev.allies)
    end

    local cont_pts = 0
    local cont_full_pts = 0
    local cont_with_ally = nil
    local cont_ally_sum = nil

    if type(continuous_points) == "table" then
        cont_pts = continuous_points.points and continuous_points.points > 0 and continuous_points.points or 0
        cont_full_pts = continuous_points.full_points and continuous_points.full_points > 0 and continuous_points.full_points or 0
        cont_with_ally = continuous_points.with_ally
        cont_ally_sum = continuous_points.ally_sum
    elseif continuous_points and continuous_points > 0 then
        cont_pts = continuous_points
    end

    if cont_full_pts > 0 then
        overflowed = overflowed + cont_full_pts
    end

    if cont_pts > 0 then
        local matched_gain = _consume_from_gains(cont_pts, nil)
        local rem = cont_pts - matched_gain

        replenished = replenished + matched_gain

        if rem > 1e-09 then
            if is_full then
                overflowed = overflowed + rem
            else
                local extra_rep = math_min(rem, rem_headroom)
                local extra_ov = rem - extra_rep

                rem_headroom = rem_headroom - extra_rep
                replenished = replenished + extra_rep
                overflowed = overflowed + extra_ov

                if extra_rep > 1e-09 then
                    _push_history(unmatched_attempts, extra_rep, now)
                end
            end
        end
    end

    if cont_pts > 0 or cont_full_pts > 0 then
        if cont_with_ally ~= nil and cont_ally_sum ~= nil then
            shareable_with_ally = shareable_with_ally + cont_with_ally
            shareable_ally_sum = shareable_ally_sum + cont_ally_sum
        else
            _credit_allies(cont_pts + cont_full_pts, default_allies)
        end
    end

    -- Step 4: Any leftover observed bar gains are unexplained fills (e.g. coherency
    -- regen, Banner < 100%, untracked blessings, or incoming peer shares).
    local unexplained_fill = 0

    for i = 1, #net_gains do
        local gain = net_gains[i]

        if gain.amount > 1e-09 then
            replenished = replenished + gain.amount
            unexplained_fill = unexplained_fill + gain.amount
            _push_history(fills, gain.amount, gain.t, gain.max_epoch, gain.max_toughness)
            _credit_allies(gain.amount, gain.allies)
        end
    end

    -- Prune history AFTER matching Steps 1-2 so a delayed sample never expires
    -- a valid <= SKEW_WINDOW match before comparing event/gain timestamps.
    _prune_history(fills, now, FILL_HISTORY_MAX_AGE)

    if is_full then
        _clear_array(unmatched_attempts)
    else
        _prune_history(unmatched_attempts, now, ATTEMPT_HISTORY_MAX_AGE)
    end

    local shareable = replenished + overflowed

    if matched_prev_attempt > 0 or matched_late_total > 0 or unexplained_fill > 0 or overflowed > 0 then
        _record_diag(self, {
            source = first_source or ((cont_pts > 0 or cont_full_pts > 0) and "continuous" or "bar_gain"),
            t = now,
            prev_deficit = prev_deficit,
            curr_deficit = curr_deficit,
            matched = matched_prev_attempt + matched_late_total,
            unresolved = unexplained_fill,
            overflowed = overflowed,
        })
    end

    return replenished, overflowed, shareable, unexplained_fill, shareable_with_ally, shareable_ally_sum
end

return Reconciler
