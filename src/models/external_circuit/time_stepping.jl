#######################################################################################################################
# Time stepping
#
# Two time step selectors are defined here:
#	- ControlStepTimestepSelector makes the time stepping land exactly on the breakpoints of the control steps (see
#	  next_breakpoint in control_steps.jl): the end of a step with a time termination, the end of a group of steps with
#	  a duration and the time points of a current series.
#	- ControlRampTimestepSelector resolves the ramp at the start of a control step (see ramped_target) with
#	  small time steps.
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
