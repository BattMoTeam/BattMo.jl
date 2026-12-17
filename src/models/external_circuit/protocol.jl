#######################################################################################################################
# Control protocol
#
# The control protocol is the sequence of control steps that drives the external circuit during a simulation. It is
# the single control framework of BattMo: every cycling protocol ("CC", "CCCV", "Function", "InputCurrentSeries",
# "Experiment" and "Generic") is first converted to the json control step structure described by the control step
# schema (see get_schema_control_steps and input/control_steps/protocol_conversion.jl). The control steps are
# validated against the schema, the "Cycle" steps are unfolded, and each step is turned into a control step instance
# (see control_steps.jl).
#
# How the controller moves through the control steps during a simulation is implemented in step_switching.jl.
#######################################################################################################################


"""
	ControlProtocol

The unfolded sequence of control steps, with for each step its index within its cycle and its cycle count.

A "Cycle" control step can be given a "Duration": the unfolded steps of the cycle then form a group, which ends after
the duration even if its steps have not terminated, and the control continues with the first step after the group.
For each step, `group_first` and `group_last` give the first and last (1-based) step indices of its group, or zero if
the step is not in a group, and `group_durations` gives the duration of the group (Inf if none).
"""
struct ControlProtocol{V <: Vector{Int}, R}
    steps::Vector{AbstractControlStep}
    step_indices::V
    cycle_counts::V
    group_first::V
    group_last::V
    group_durations::Vector{Float64}
    final_cycle_count::Int  # cycle count once the last control step has terminated
    maximum_current::R      # used to limit the Newton updates of the current, zero if unknown
    rated_capacity::R
    initial_state_of_charge::R
end


"""
	ControlProtocol(cycling_protocol, input; capacity = nothing, T = Float64)

Set up the control protocol from a cycling protocol. The capacity (in Ah) is used for the C-rates and the state of
charge. A "Capacity" (or, for the "Sequence" protocol, a "RateCapacity") given in the cycling protocol takes
precedence. If no capacity is given, the theoretical cell capacity is computed from the cell parameters.

If the "RampUp" model setting is given, the target is ramped at the start of each current, voltage and rest control
step, from the current or voltage at the end of the previous step to the target of the step, see `ramped_target`.
"""
function ControlProtocol(cycling_protocol::CyclingProtocol, input; capacity = nothing, T = Float64)

    use_ramp_up = haskey(input.model_settings, "RampUp")

    ramp_up_time = haskey(input.simulation_settings, "RampUpTime") ? input.simulation_settings["RampUpTime"] : 100

    if haskey(cycling_protocol, "Capacity")
        capacity = cycling_protocol["Capacity"]
    elseif haskey(cycling_protocol, "RateCapacity")
        capacity = cycling_protocol["RateCapacity"]
    elseif isnothing(capacity)
        capacity = compute_cell_theoretical_capacity(input.cell_parameters)
    end

    control_steps = cycling_protocol_to_control_steps(cycling_protocol)

    return ControlProtocol(
        control_steps, cycling_protocol["InitialStateOfCharge"];
        capacity = capacity, use_ramp_up = use_ramp_up, ramp_up_time = ramp_up_time, T = T
    )
end


"""
	ControlProtocol(control_steps, initial_state_of_charge; capacity, use_ramp_up = true, ramp_up_time = 100, T = Float64)

Set up the control protocol from a list of control steps following the control step schema. The capacity (in Ah) is
used to convert C-rates to currents and to compute the state of charge.
"""
function ControlProtocol(
        control_steps::AbstractVector, initial_state_of_charge;
        capacity,
        use_ramp_up = true,
        ramp_up_time = 100,
        T = Float64
    )

    validate_control_steps(control_steps)

    unfolded_steps = unfold_control_steps(control_steps)

    for s in unfolded_steps[1:(end - 1)]
        if !haskey(s.step, "Termination")
            error("Only the last control step can be given without termination, since it then lasts until the end of the simulation.")
        end
    end

    steps = AbstractControlStep[setup_control_step(s.step, capacity, use_ramp_up, ramp_up_time) for s in unfolded_steps]
    step_indices = Int[s.step_index for s in unfolded_steps]
    cycle_counts = Int[s.cycle_count for s in unfolded_steps]

    group_ids = Int[s.group for s in unfolded_steps]
    group_first = Int[g == 0 ? 0 : findfirst(==(g), group_ids) for g in group_ids]
    group_last = Int[g == 0 ? 0 : findlast(==(g), group_ids) for g in group_ids]
    group_durations = Float64[s.group_duration for s in unfolded_steps]

    # Once the experiment is done, the cycle count is increased if the experiment ends with a cycle, in the same way
    # as when a new cycle starts.
    final_cycle_count = last(cycle_counts) + (last(control_steps)["ControlType"] == "Cycle" ? 1 : 0)

    maximum_current_value = maximum(maximum_current(step, capacity) for step in steps)

    R = promote_type(T, typeof(capacity), typeof(initial_state_of_charge), typeof(maximum_current_value))

    return ControlProtocol{Vector{Int}, R}(
        steps, step_indices, cycle_counts, group_first, group_last, group_durations,
        final_cycle_count, maximum_current_value, capacity, initial_state_of_charge
    )
end


"""
	unfold_control_steps(control_steps)

Unfold the "Cycle" control steps into a flat list. Each entry of the returned list is a named tuple with the control
step dictionary, its index within the current cycle, the cycle count, and the group (an id, zero if none) and group
duration (Inf if none) given by an enclosing "Cycle" step with a "Duration". Each repetition of an outermost "Cycle"
step starts a new cycle.
"""
function unfold_control_steps(control_steps)

    unfolded = NamedTuple{(:step, :step_index, :cycle_count, :group, :group_duration), Tuple{Any, Int, Int, Int, Float64}}[]
    counter = (step_index = Ref(0), cycle_count = Ref(0), group_count = Ref(0))

    unfold_control_steps!(unfolded, control_steps, counter, true, (group = 0, group_duration = Inf))

    return unfolded
end

function unfold_control_steps!(unfolded, control_steps, counter, outermost, group)

    for step in control_steps

        if step["ControlType"] == "Cycle"

            cycle_group = group
            if haskey(step, "Duration")
                if group.group != 0
                    error("A cycle with a Duration cannot be nested in another cycle with a Duration.")
                end
                duration = float(step["Duration"])
                if !(duration > 0)
                    error("The Duration of a cycle must be positive, got $duration.")
                end
                counter.group_count[] += 1
                cycle_group = (group = counter.group_count[], group_duration = duration)
            end

            for _ in 1:step["NumberOfCycles"]
                outermost && start_new_cycle!(unfolded, counter)
                unfold_control_steps!(unfolded, step["ControlSteps"], counter, false, cycle_group)
            end

            # Steps following an outermost cycle belong to a new cycle
            outermost && start_new_cycle!(unfolded, counter)

        else
            push!(
                unfolded, (
                    step = step, step_index = counter.step_index[], cycle_count = counter.cycle_count[],
                    group = group.group, group_duration = group.group_duration,
                )
            )
            counter.step_index[] += 1
        end
    end

    return unfolded
end


function start_new_cycle!(unfolded, counter)
    # Only start a new cycle if the current one already contains steps, so that no cycle number is skipped
    return if !isempty(unfolded) && last(unfolded).cycle_count == counter.cycle_count[]
        counter.cycle_count[] += 1
        counter.step_index[] = 0
    end
end


"""
	setup_control_step(step, capacity, use_ramp_up, ramp_up_time)

Create a control step instance from its json description.
"""
function setup_control_step(step::AbstractDict, capacity, use_ramp_up, ramp_up_time)

    control_type = step["ControlType"]
    termination = setup_termination(get(step, "Termination", nothing), capacity)

    # json integers are converted to floats
    value = haskey(step, "Value") ? float(step["Value"]) : nothing

    if control_type == "Current"
        if haskey(step, "CRate")
            return CurrentStep(float(step["CRate"]), step["Direction"], termination; is_c_rate = true, use_ramp_up, ramp_up_time)
        else
            return CurrentStep(value, step["Direction"], termination; use_ramp_up, ramp_up_time)
        end
    elseif control_type == "Voltage"
        return VoltageStep(value, termination; use_ramp_up, ramp_up_time)
    elseif control_type == "Power"
        return PowerStep(value, step["Direction"], termination)
    elseif control_type == "Rest"
        return RestStep(termination; use_ramp_up, ramp_up_time)
    elseif control_type == "CurrentFunction"
        current_function = setup_function_from_function_name(step["FunctionName"]; file_path = get(step, "FilePath", nothing))
        return CurrentFunctionStep(current_function, termination)
    elseif control_type == "CurrentSeries"
        return setup_current_series_step(
            float.(step["Times"]), float.(step["Currents"]),
            float(get(step, "LowerVoltageLimit", -Inf)), float(get(step, "UpperVoltageLimit", Inf)), termination
        )
    else
        error("Control type $control_type not recognized.")
    end

end


"""
Current at the start of the simulation, used to initialize the state.
"""
function initial_current(protocol::ControlProtocol)
    return initial_current(protocol.steps[1], protocol.rated_capacity)
end


"""
	experiment_is_finished(protocol, controller)

The experiment is finished when the last control step has terminated.
"""
function experiment_is_finished(protocol::ControlProtocol, controller)
    return controller.step_count >= length(protocol.steps)
end

is_last_control_step(protocol::ControlProtocol, controller) = controller.step_count == length(protocol.steps) - 1

"""
	experiment_has_ended(protocol, controller, state)

Whether the converged `state`, with its `controller`, ends the experiment: the state has reached the limit of the last
control step (see limit_is_reached; time steps that jump past its termination region are cut, see
last_step_is_overshot), or the duration of the last group of steps has run out. The simulation stops with this state,
see ExperimentEnd in simulation.jl.
"""
function experiment_has_ended(protocol::ControlProtocol, controller, state)
    if experiment_is_finished(protocol, controller)
        return true
    elseif group_time_is_up(protocol, controller)
        return step_count_after_group(protocol, controller) >= length(protocol.steps)
    elseif is_last_control_step(protocol, controller)
        return limit_is_reached(controller.step.termination, state)
    else
        return false
    end
end


#############################################################
# Groups of control steps with a duration

# A group ends when less than this time (in seconds) is left. The time stepping lands on the end of a group (see
# time_stepping.jl), so this only absorbs round-off.
const GROUP_TIME_TOLERANCE = 1.0e-3

"""
Time left in the group of the current control step of the controller, or `nothing` if the step is not in a group.
"""
function remaining_group_time(protocol::ControlProtocol, controller)
    index = controller.step_count + 1
    if index > length(protocol.steps) || protocol.group_first[index] == 0
        return nothing
    end
    return protocol.group_durations[index] - (controller.time - controller.group_start_time)
end

"""
Whether the duration of the group of the current control step has run out. The control then continues with the first
step after the group, see update_control_step!.
"""
function group_time_is_up(protocol::ControlProtocol, controller)
    remaining = remaining_group_time(protocol, controller)
    return !isnothing(remaining) && remaining <= GROUP_TIME_TOLERANCE
end

"""
Step count of the first step after the group of the current control step.
"""
step_count_after_group(protocol::ControlProtocol, controller) = protocol.group_last[controller.step_count + 1]
