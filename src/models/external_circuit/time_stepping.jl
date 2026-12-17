#######################################################################################################################
# Time stepping
#
# Three time step selectors are defined here:
#	- ControlStepTimestepSelector makes the time stepping land exactly on the breakpoints of the control steps (see
#	  next_breakpoint in control_steps.jl): the end of a step with a time termination, the end of a group of steps with
#	  a duration and the time points of a current series.
#	- ControlRampTimestepSelector resolves the ramp at the start of a control step (see ramped_target) with
#	  small time steps.
#	- ControlLimitTimestepSelector makes the time stepping land within the narrow window in which the last control
#	  step ends (see experiment_has_ended), after a time step has overshot it.
#
# Jutul takes the minimum of the time steps proposed by the selectors and then clamps it to the allowed increase and
# decrease of the time step. The limits are therefore also applied in `valid_timestep`, which is called after the
# clamping.
#######################################################################################################################


"""
	ControlStepTimestepSelector()

Time step selector that makes the time stepping land exactly on the breakpoints of the control steps. The breakpoints
are relative to the start of a step, which is only known once the step has started, so they are computed during the
simulation from the controller of the last converged state.

The time to the next breakpoint is divided into equal time steps no longer than the maximum time step, and, after the
first time step, twice the previous time step. In this way, the last time step before a breakpoint is not a tiny one.
Time points of a current series closer than `SERIES_GAP_FRACTION` times this longest time step are skipped, see
next_breakpoint.
"""
mutable struct ControlStepTimestepSelector <: Jutul.AbstractTimestepSelector
    maximum_timestep::Float64 # limit for the next time step, Inf if there is none
end

ControlStepTimestepSelector() = ControlStepTimestepSelector(Inf)

function Jutul.pick_first_timestep(sel::ControlStepTimestepSelector, sim, config, dT, forces)
    return update_maximum_timestep!(sel, sim, config[:max_timestep])
end

function Jutul.pick_next_timestep(sel::ControlStepTimestepSelector, sim, config, dt_prev, dT, forces, reports, current_reports, step_index, new_step)
    return update_maximum_timestep!(sel, sim, min(config[:max_timestep], 2 * dt_prev))
end

Jutul.valid_timestep(sel::ControlStepTimestepSelector, dt) = min(dt, sel.maximum_timestep)


# Fraction of the longest time step below which the time points of a current series are not landed on
const SERIES_GAP_FRACTION = 1.0e-2

function update_maximum_timestep!(sel::ControlStepTimestepSelector, sim, longest)

    model = get_simulator_model(sim)
    protocol = model[:Control].system.protocol
    _, state0 = control_states(get_simulator_storage(sim), model)

    minimum_series_gap = isfinite(longest) ? SERIES_GAP_FRACTION * longest : 0.0
    dt = time_to_next_breakpoint(protocol, state0[:Controller], state0; minimum_series_gap)

    if isfinite(dt) && isfinite(longest) && longest > 0
        dt = dt / ceil(dt / longest)
    end

    sel.maximum_timestep = dt

    return sel.maximum_timestep
end


"""
	ControlRampTimestepSelector(ramp_steps)

Time step selector that resolves the ramp at the start of a control step (see ramped_target) with time steps
of `ramp_up_time / ramp_steps`. It limits the time step while the ramp is active, and also when the control is expected
to switch to a step with a ramp in the next time step, since the ramp starts at the beginning of the time step in which
the control switches.

The ramp at the start of the simulation is not handled here: it is resolved by the refinement of the first time steps,
see setup_timesteps.
"""
mutable struct ControlRampTimestepSelector <: Jutul.AbstractTimestepSelector
    ramp_steps::Int
    maximum_timestep::Float64 # limit for the next time step, Inf if there is none
end

ControlRampTimestepSelector(ramp_steps) = ControlRampTimestepSelector(Int(ramp_steps), Inf)

function Jutul.pick_first_timestep(sel::ControlRampTimestepSelector, sim, config, dT, forces)
    sel.maximum_timestep = Inf
    return sel.maximum_timestep
end

function Jutul.pick_next_timestep(sel::ControlRampTimestepSelector, sim, config, dt_prev, dT, forces, reports, current_reports, step_index, new_step)

    model = get_simulator_model(sim)
    protocol = model[:Control].system.protocol
    _, state0 = control_states(get_simulator_storage(sim), model)

    sel.maximum_timestep = ramp_timestep(protocol, state0[:Controller], state0, sel.ramp_steps)

    return sel.maximum_timestep
end

Jutul.valid_timestep(sel::ControlRampTimestepSelector, dt) = min(dt, sel.maximum_timestep)


"""
Whether a control step ramps its target at its start, see ramped_target.
"""
has_ramp(step::AbstractControlStep) = false
has_ramp(step::Union{CurrentStep, VoltageStep, RestStep}) = step.use_ramp_up && step.ramp_up_time > 0

"""
Longest ramp time of the control steps of the protocol, zero if no step has a ramp.
"""
control_rampup_time(protocol::ControlProtocol) = maximum((step.ramp_up_time for step in protocol.steps if has_ramp(step)); init = 0.0)


"""
Time step limit that resolves the ramp of the current control step, or of the step the control is expected to switch
to. Inf if there is no ramp to resolve.
"""
function ramp_timestep(protocol::ControlProtocol, controller, state, ramp_steps)

    if experiment_is_finished(protocol, controller)
        return Inf
    end

    step = controller.step

    # The ramp of the first control step starts with the simulation, see the docstring of ControlRampTimestepSelector
    if controller.step_count > 0 && has_ramp(step) && ramp_is_active(step, controller)
        return step.ramp_up_time / ramp_steps
    end

    next_index = expected_next_step(protocol, controller, state)

    if !isnothing(next_index) && next_index <= length(protocol.steps) && has_ramp(protocol.steps[next_index])
        return protocol.steps[next_index].ramp_up_time / ramp_steps
    end

    return Inf
end


"""
(1-based) index of the control step that the control is expected to switch to in the next time step, or `nothing` if
no switch is expected. See update_control_step! for when the control switches.
"""
function expected_next_step(protocol::ControlProtocol, controller, state)

    if group_time_is_up(protocol, controller)
        return step_count_after_group(protocol, controller) + 1
    elseif !get_switch_prediction_status(controller.step.termination, state).before_termination_region
        return controller.step_count + 2
    else
        return nothing
    end

end


"""
Time from the last converged state to the next breakpoint of the control steps, including the end of the group of the
current step (see ControlProtocol). If the state is in the termination region of the current step, the control will
probably switch in the next time step, so that the breakpoints of the next step (starting now) are also taken into
account. If the duration of the group has run out, the control switches to the first step after the group in the next
time step.
"""
function time_to_next_breakpoint(protocol::ControlProtocol, controller, state; minimum_series_gap = 0.0)

    if experiment_is_finished(protocol, controller)
        return Inf
    end

    if group_time_is_up(protocol, controller)
        return time_to_first_breakpoint(protocol, step_count_after_group(protocol, controller) + 1)
    end

    step = controller.step
    time_in_step = value(controller.time - controller.step_start_time)

    dt = next_breakpoint(step, time_in_step; minimum_series_gap) - time_in_step

    remaining = remaining_group_time(protocol, controller)
    if !isnothing(remaining)
        dt = min(dt, value(remaining))
    end

    next_index = controller.step_count + 2
    if next_index <= length(protocol.steps) && !get_status_on_termination_region(step.termination, state).before_termination_region
        dt = min(dt, time_to_first_breakpoint(protocol, next_index))
    end

    return dt
end


"""
Time from the start of the step with (1-based) index `index` to its first breakpoint, including the end of the group
that the step starts, if any.
"""
function time_to_first_breakpoint(protocol::ControlProtocol, index)

    if index > length(protocol.steps)
        return Inf
    end

    dt = next_breakpoint(protocol.steps[index], 0.0)

    if protocol.group_first[index] == index
        dt = min(dt, protocol.group_durations[index])
    end

    return dt
end


"""
	ControlLimitTimestepSelector()

Time step selector that makes the time stepping land on the limit of the last control step. The experiment ends with
the first converged state that has reached the limit (see experiment_has_ended), and a state past the termination
region of the last step is rejected (see last_step_is_overshot). The states that end the experiment therefore lie in a
narrow window around the limit, of the width of the tolerance of the termination. Near the end of a discharge the
voltage drops steeply, and halving the rejected time steps, as Jutul does, may not land in this window before the
number of time step cuts runs out.

The post-ministep hook (see solver_configuration) records the rejected state with record_overshoot!. Between the last
converged state and the rejected one, the termination quantities are interpolated linearly in time, and the time step
is limited to the time at which they reach the limit plus half the tolerance (past the limit, within the termination
region), both when the time step is cut and when the next time step is picked.
"""
mutable struct ControlLimitTimestepSelector <: Jutul.AbstractTimestepSelector
    # Termination quantities of the last rejected state, see limit_quantities. `nothing` if there is none.
    overshoot::Union{Nothing, NamedTuple}
    maximum_timestep::Float64 # limit for the next time step, Inf if there is none
end

ControlLimitTimestepSelector() = ControlLimitTimestepSelector(nothing, Inf)

"""
Quantities of a controller that the terminations of the last control step are evaluated on, see limit_value.
"""
function limit_quantities(controller)
    return (
        step_count = controller.step_count,
        time = value(controller.time),
        voltage = value(controller.voltage),
        current = value(controller.current),
        state_of_charge = value(controller.state_of_charge),
    )
end

"""
	record_overshoot!(sel, controller)

Record the state of `controller`, which is past the termination region of the last control step and has been rejected.
"""
function record_overshoot!(sel::ControlLimitTimestepSelector, controller)
    sel.overshoot = limit_quantities(controller)
    return sel
end

function Jutul.pick_first_timestep(sel::ControlLimitTimestepSelector, sim, config, dT, forces)
    sel.overshoot = nothing
    sel.maximum_timestep = Inf
    return sel.maximum_timestep
end

function Jutul.pick_next_timestep(sel::ControlLimitTimestepSelector, sim, config, dt_prev, dT, forces, reports, current_reports, step_index, new_step)
    sel.maximum_timestep = time_to_limit(sel, sim)
    return sel.maximum_timestep
end

Jutul.valid_timestep(sel::ControlLimitTimestepSelector, dt) = min(dt, sel.maximum_timestep)

function Jutul.pick_cut_timestep(sel::ControlLimitTimestepSelector, sim, config, dt, dT, forces, reports, cut_count)
    # Jutul takes the smallest of the time steps proposed by the selectors. The other selectors halve the time step,
    # and stop the simulation when the time step cuts have run out.
    return time_to_limit(sel, sim)
end

"""
Time from the last converged state to the time at which the termination of the last control step is expected to be
past its limit by half its tolerance, see ControlLimitTimestepSelector. Inf if no rejected state of the
same control step is recorded after the last converged state.
"""
function time_to_limit(sel::ControlLimitTimestepSelector, sim)
    overshoot = sel.overshoot
    if isnothing(overshoot)
        return Inf
    end
    model = get_simulator_model(sim)
    protocol = model[:Control].system.protocol
    _, state0 = control_states(get_simulator_storage(sim), model)
    controller0 = state0[:Controller]
    start = limit_quantities(controller0)
    if overshoot.step_count != start.step_count || !is_last_control_step(protocol, controller0) || overshoot.time <= start.time
        return Inf
    end
    return interpolated_time_to_limit(controller0.step.termination, start, overshoot)
end

"""
	interpolated_time_to_limit(termination, start, overshoot)

Time after `start` at which the quantity of `termination`, interpolated linearly between the converged state `start`
and the rejected state `overshoot` (see limit_quantities), is past the limit by half the tolerance: within the
termination region, and past the limit itself. Inf for a termination that is not overshot.
"""
function interpolated_time_to_limit(T::Union{VoltageTermination, CurrentTermination, StateOfChargeTermination}, start, overshoot)

    comparison = T.comparison
    v0 = limit_value(T, start)
    v1 = limit_value(T, overshoot)
    if comparison == "absolute value above" || comparison == "absolute value below"
        v0, v1 = abs(v0), abs(v1)
    end
    target = limit_target(T)
    if comparison == "above" || comparison == "absolute value above"
        aim = target + T.tolerance / 2
        crosses = v0 < aim < v1
    else
        aim = target - T.tolerance / 2
        crosses = v0 > aim > v1
    end
    if !crosses
        return Inf
    end
    return (overshoot.time - start.time) * (v0 - aim) / (v0 - v1)
end

function interpolated_time_to_limit(T::AnyTermination, start, overshoot)
    return minimum((interpolated_time_to_limit(condition, start, overshoot) for condition in T.conditions); init = Inf)
end

interpolated_time_to_limit(T::AbstractTerminationCriterion, start, overshoot) = Inf

limit_value(::VoltageTermination, q) = q.voltage
limit_value(::CurrentTermination, q) = q.current
limit_value(::StateOfChargeTermination, q) = q.state_of_charge

limit_target(T::VoltageTermination) = T.end_voltage
limit_target(T::CurrentTermination) = T.end_current
limit_target(T::StateOfChargeTermination) = T.end_state_of_charge
