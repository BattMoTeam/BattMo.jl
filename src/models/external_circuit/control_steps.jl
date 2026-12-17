#######################################################################################################################
# Control steps
#
# This script defines different control step types:
#	- CurrentStep: current controlled control step
#	- VoltageStep: voltage controlled control step
#	- RestStep: control step where the current is set to zero
#	- PowerStep: power controlled control step
#	- CurrentFunctionStep: the current is given by a function of time and voltage
#	- CurrentSeriesStep: the current is interpolated from a time series, with voltage limits
#
# The control steps are set up from their json description, see setup_control_step in protocol.jl
#######################################################################################################################

export sineup

##################################################
# Define the abstract type

abstract type AbstractControlStep end


##################################################
# Define the different control step types

"""
Constant current, given in A or, if `is_c_rate` is true, as a C-rate. A C-rate is converted to a current with the
capacity parameter of the external circuit model, see the control equation. If `use_ramp_up` is true, the current is
ramped at the beginning of the step, from the current at the end of the previous step (zero at the start of the
simulation) to the value of the step, see `ramped_target`.
"""
struct CurrentStep{R} <: AbstractControlStep
    value::R
    is_c_rate::Bool
    direction::String
    termination::AbstractTerminationCriterion
    use_ramp_up::Bool
    ramp_up_time::Float64
end

function CurrentStep(value, direction, termination; is_c_rate = false, use_ramp_up = false, ramp_up_time = 0.0)
    return CurrentStep(value, is_c_rate, direction, termination, use_ramp_up, Float64(ramp_up_time))
end

"""
Constant voltage, given in V. If `use_ramp_up` is true, the voltage is ramped at the beginning of the step, from the
voltage at the end of the previous step to the value of the step, see `ramped_target`. A voltage step that starts the
simulation is not ramped.
"""
struct VoltageStep{R} <: AbstractControlStep
    value::R
    termination::AbstractTerminationCriterion
    use_ramp_up::Bool
    ramp_up_time::Float64
end

function VoltageStep(value, termination; use_ramp_up = false, ramp_up_time = 0.0)
    return VoltageStep(value, termination, use_ramp_up, Float64(ramp_up_time))
end

"""
Zero current. If `use_ramp_up` is true, the current is ramped down to zero at the beginning of the step, see
`ramped_target`.
"""
struct RestStep <: AbstractControlStep
    termination::AbstractTerminationCriterion
    use_ramp_up::Bool
    ramp_up_time::Float64
end

function RestStep(termination; use_ramp_up = false, ramp_up_time = 0.0)
    return RestStep(termination, use_ramp_up, Float64(ramp_up_time))
end

"""
Constant power, given in W.
"""
struct PowerStep{R} <: AbstractControlStep
    value::R
    direction::String
    termination::AbstractTerminationCriterion
end

"""
The current is given by a function `current_function(time, voltage)` where time is the time since the start of the
step. The current is positive for discharge.
"""
struct CurrentFunctionStep <: AbstractControlStep
    current_function::Function
    termination::AbstractTerminationCriterion
end

"""
The current is interpolated from a time series, where the times are relative to the start of the step. The current is
positive for discharge. When the voltage reaches the lower limit during discharge or the upper limit during charge,
the step switches to voltage control at the limit.

Each time step applies the average of the piecewise-linear input over the time step:
`I_average * dt = integral(I_input(t), t_start..t_end)`. This preserves the accumulated signed charge to numerical
precision, including when time steps are cut, while current control is active. Voltage control can change the
delivered charge. Intervals spanning a sign change need not preserve separate charge and discharge totals.
"""
struct CurrentSeriesStep{R} <: AbstractControlStep
    times::Vector{R}
    current_function::Any # interpolator, callable as current_function(time)
    cumulative_charge::Vector{R} # integral of the input current from the first time point, at each time point
    lower_voltage_limit::R
    upper_voltage_limit::R
    termination::AbstractTerminationCriterion
end

function setup_current_series_step(times::AbstractVector, currents::AbstractVector, lower_voltage_limit, upper_voltage_limit, termination)

    @assert length(times) == length(currents) "Times and Currents must have the same length"
    @assert length(times) >= 1 "Times and Currents must be non-empty"
    @assert issorted(times, lt = <) "Times must be strictly increasing"

    R = promote_type(eltype(times), eltype(currents), typeof(lower_voltage_limit), typeof(upper_voltage_limit))
    R = promote_type(R, typeof(zero(R) / 2))
    times = convert(Vector{R}, times)
    currents = convert(Vector{R}, currents)
    current_function = get_1d_interpolator(times, currents, cap_endpoints = true)

    cumulative_charge = length(times) > 1 ? convert(Vector{R}, cumtrapz(times, currents)) : zeros(R, length(times))

    return CurrentSeriesStep{R}(times, current_function, cumulative_charge, R(lower_voltage_limit), R(upper_voltage_limit), termination)
end


"""
	average_series_current(step, start_time, end_time)

Average of the piecewise-linear input current of the series over the interval (times relative to the start of the
step), including the interior time points. For `end_time > start_time`, the returned value satisfies
`I_average * (end_time - start_time) = integral(I_input(t), start_time..end_time)` to numerical precision.
"""
function average_series_current(step::CurrentSeriesStep, start_time, end_time)

    start_current = step.current_function(start_time)
    end_current = step.current_function(end_time)

    if end_time <= start_time
        return end_current
    end

    first_interior = searchsortedlast(step.times, start_time) + 1
    last_interior = searchsortedfirst(step.times, end_time) - 1

    # Time steps that stay within one linear segment
    if first_interior > last_interior
        return (start_current + end_current) / 2
    end

    # Use the integrated profile between the interior time points; only the two partial end segments need work.
    first_time = step.times[first_interior]
    last_time = step.times[last_interior]
    first_current = step.current_function(first_time)
    last_current = step.current_function(last_time)

    charge = (first_time - start_time) * (start_current + first_current) / 2
    charge += step.cumulative_charge[last_interior] - step.cumulative_charge[first_interior]
    charge += (end_time - last_time) * (last_current + end_current) / 2

    return charge / (end_time - start_time)
end


###########################################################################
# Value of a CurrentStep at a given time (in A or as C-rate, see CurrentStep), including the ramp up and the sign

function get_current_value(step::CurrentStep, time::Real)

    time, current, ramp_up_time = promote(time, step.value, step.ramp_up_time)

    if step.use_ramp_up && time <= ramp_up_time
        value = sineup(0.0, current, 0.0, ramp_up_time, time)
    else
        value = current
    end

    return adjust_current_sign(value, step.direction)
end

"""
	ramp_is_active(step, controller)

Whether the target of the step is being ramped, see `ramped_target`.
"""
ramp_is_active(step::AbstractControlStep, controller) = false

function ramp_is_active(step::Union{CurrentStep, RestStep}, controller)
    return step.use_ramp_up && controller.time - controller.step_start_time < step.ramp_up_time
end

# There is no voltage to ramp from at the start of the simulation
function ramp_is_active(step::VoltageStep, controller)
    return step.use_ramp_up && controller.step_count > 0 && controller.time - controller.step_start_time < step.ramp_up_time
end

"""
	ramped_target(step, controller, target, start_value)

Ramp at the beginning of a control step: with a sine ramp, the target goes from `start_value` (the current or voltage
at the end of the previous step, a current of zero at the start of the simulation) to `target` within
`step.ramp_up_time` after the start of the step. Both values are in the units of the target (A, C-rate or V).
"""
function ramped_target(step::Union{CurrentStep, VoltageStep, RestStep}, controller, target, start_value)
    if ramp_is_active(step, controller)
        time_in_step = controller.time - controller.step_start_time
        return start_value + sineup(0.0, target - start_value, 0.0, step.ramp_up_time, time_in_step)
    else
        return target
    end
end

"""
The currents are positive for discharge and negative for charge.
"""
function adjust_current_sign(I, direction)
    if direction == "discharging"
        return I
    elseif direction == "charging"
        return -I
    else
        error("The direction $direction is not recognized.")
    end
end

"""
sineup rampup function
"""
function sineup(y1, y2, x1, x2, x)
    #SINEUP Creates a sine ramp function
    #
    #   res = sineup(y1, y2, x1, x2, x) creates a sine ramp
    #   starting at value y1 at point x1 and ramping to value y2 at
    #   point x2 over the vector x.
    y1, y2, x1, x2, x = promote(y1, y2, x1, x2, x)
    T = typeof(x)

    dy = y1 - y2
    dx = abs(x1 - x2)

    res = zero(T)

    if (x >= x1) && (x <= x2)
        res = dy / 2.0 .* cos(pi .* (x - x1) ./ dx) + y1 - (dy / 2)
    end

    if (x > x2)
        res .+= y2
    end

    if (x < x1)
        res .+= y1
    end

    return res

end


##################################################
# Initial current values. The capacity (in Ah) is used for C-rates.

function initial_current(step::CurrentStep, capacity)
    value = get_current_value(step, 0.0)
    return step.is_c_rate ? value * capacity : value
end

# For power, voltage and function control, the current is not known before solving. Zero is used as initial guess.

initial_current(step::AbstractControlStep, capacity) = 0.0

function initial_current(step::CurrentSeriesStep, capacity)
    return step.current_function(0.0)
end


##################################################
# Breakpoints: times (relative to the start of the step) that the time stepping should land on exactly, see
# time_stepping.jl. Returns the first breakpoint after `time_in_step`, or Inf if there is none.
#
# The time points of a current series that are less than `minimum_series_gap` after `time_in_step` are skipped: such
# a time step could not resolve the change of the current anyway, and can be too short to converge. The charge is
# still exact, since each time step applies the average of the series current over the time step (see
# CurrentSeriesStep).

function next_breakpoint(step::AbstractControlStep, time_in_step; minimum_series_gap = 0.0)
    return next_breakpoint(step.termination, time_in_step)
end

function next_breakpoint(step::CurrentSeriesStep, time_in_step; minimum_series_gap = 0.0)
    gap = max(BREAKPOINT_TOLERANCE, minimum_series_gap)
    index = findfirst(t -> t > time_in_step + gap, step.times)
    series_breakpoint = isnothing(index) ? Inf : step.times[index]
    return min(series_breakpoint, next_breakpoint(step.termination, time_in_step))
end


##################################################
# Maximum current of a step, used to limit the Newton updates of the current. Zero means unknown.

maximum_current(step::AbstractControlStep, capacity) = 0.0
maximum_current(step::CurrentStep, capacity) = step.is_c_rate ? abs(step.value * capacity) : abs(step.value)


##################################################
# Control target
#
# Given the control step, the target value of the control equation is set in the controller, together with whether
# the target is a voltage or a current.

function update_control_target!(state, state0, step::PowerStep)

    power = step.value
    voltage = state.Controller.voltage

    current = power / voltage

    state.Controller.target = adjust_current_sign(current, step.direction)
    return state.Controller.target_is_voltage = false

end

function update_control_target!(state, state0, step::CurrentStep)

    controller = state.Controller

    target = adjust_current_sign(step.value, step.direction)

    # The ramp starts from the current (in A) at the start of the step. For a C-rate, it is converted to a C-rate, so
    # that the target stays a C-rate and keeps its dependency on the capacity parameter.
    start_value = controller.step_start_current
    if step.is_c_rate && ramp_is_active(step, controller)
        start_value = start_value / value(only(state.Capacity))
    end

    controller.target = ramped_target(step, controller, target, start_value)
    controller.target_is_voltage = false
    return controller.target_is_c_rate = step.is_c_rate

end

function update_control_target!(state, state0, step::VoltageStep)
    controller = state.Controller
    controller.target = ramped_target(step, controller, step.value, controller.step_start_voltage)
    return controller.target_is_voltage = true
end

function update_control_target!(state, state0, step::RestStep)
    controller = state.Controller
    controller.target = ramped_target(step, controller, 0.0, controller.step_start_current)
    return controller.target_is_voltage = false
end

function update_control_target!(state, state0, step::CurrentFunctionStep)

    controller = state.Controller
    time = controller.time - controller.step_start_time

    controller.target = step.current_function(time, controller.voltage)
    return controller.target_is_voltage = false

end

function update_control_target!(state, state0, step::CurrentSeriesStep)

    # Relative tolerance for voltage hysteresis: if the voltage is within this fraction of the limit, we remain in
    # voltage control to avoid oscillating between current and voltage control during the Newton iterations.
    hysteresis_tolerance = 1.0e-4

    controller = state.Controller
    E = controller.voltage

    # The current is averaged over the time step, see CurrentSeriesStep. If the step started within this time step,
    # the time step starts at the start of the step.
    end_time = controller.time - controller.step_start_time
    start_time = max(state0.Controller.time - controller.step_start_time, zero(end_time))

    current = average_series_current(step, start_time, end_time)

    # Determine which voltage limit is relevant based on the sign of the prescribed current, then check whether the
    # voltage has crossed that limit.
    if current > 0
        target_is_voltage = E <= step.lower_voltage_limit
    elseif current < 0
        target_is_voltage = E >= step.upper_voltage_limit
    else
        target_is_voltage = false
    end

    # Hysteresis: if the step was already in voltage control in the previous converged state, stay in voltage control
    # as long as the limit is still binding.
    controller0 = state0.Controller
    if controller0.step_count == controller.step_count && controller0.target_is_voltage && !target_is_voltage
        if current > 0 && E <= step.lower_voltage_limit * (1 + hysteresis_tolerance)
            target_is_voltage = true
        elseif current < 0 && E >= step.upper_voltage_limit * (1 - hysteresis_tolerance)
            target_is_voltage = true
        end
    end

    if target_is_voltage
        controller.target = current >= 0 ? step.lower_voltage_limit : step.upper_voltage_limit
    else
        controller.target = current
    end
    return controller.target_is_voltage = target_is_voltage

end
