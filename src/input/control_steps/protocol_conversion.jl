#######################################################################################################################
# Protocol conversion
#
# All cycling protocols are run by the control protocol of the external circuit model (see
# models/external_circuit/protocol.jl). This script converts each cycling protocol to the json control step structure
# described by the control step schema (see get_schema_control_steps):
#	- "Generic": the control steps are given directly
#	- "Experiment": experiment strings, see experiment_strings.jl
#	- "CC": constant current, possibly cycling between charge and discharge
#	- "CCCV": cycles of constant current discharge, rest, constant current charge and constant voltage hold
#	- "Function": the current is given by a function of time and voltage
#	- "InputCurrentSeries": the current is interpolated from a time series, with voltage limits
#	- "Rest": zero current during a given duration
#	- "Sequence": a list of "CC", "CCCV" and "Rest" protocols run one after the other
#######################################################################################################################

export cycling_protocol_to_control_steps


"""
	cycling_protocol_to_control_steps(cycling_protocol)

Convert a cycling protocol to a list of control steps following the control step schema.
"""
function cycling_protocol_to_control_steps(cycling_protocol)

    protocol = cycling_protocol["Protocol"]

    if protocol == "Generic"
        return cycling_protocol["ControlSteps"]
    elseif protocol == "Experiment"
        return experiment_to_control_steps(cycling_protocol["Experiment"])
    elseif protocol == "CC"
        return cc_to_control_steps(cycling_protocol)
    elseif protocol == "CCCV"
        return cccv_to_control_steps(cycling_protocol)
    elseif protocol == "Function"
        return function_to_control_steps(cycling_protocol)
    elseif protocol == "InputCurrentSeries"
        return input_current_series_to_control_steps(cycling_protocol)
    elseif protocol == "Rest"
        return [rest_step(cycling_protocol)]
    elseif protocol == "Sequence"
        return sequence_to_control_steps(cycling_protocol)
    else
        error("Protocol $protocol not recognized.")
    end

end


# Relative tolerance of the voltage limits of the CC and CCCV protocols. A CC step of a "Sequence" protocol can set
# its own tolerance with "VoltageTolerance": near an empty or full electrode, the default band can be too narrow for a
# time step to end in it.
const CC_VOLTAGE_TOLERANCE = 1.0e-4

# Relative tolerance of the "CVCurrentCutoff" of the CCCV protocol
const CV_CURRENT_CUTOFF_TOLERANCE = 1.0e-2


function voltage_limit_termination(voltage, comparison; tolerance = CC_VOLTAGE_TOLERANCE)
    return Dict{String, Any}("Quantity" => "Voltage", "Value" => voltage, "Comparison" => comparison, "Tolerance" => tolerance)
end

function cc_discharge_step(cycling_protocol)
    return Dict{String, Any}(
        "ControlType" => "Current",
        "CRate" => cycling_protocol["DRate"],
        "Direction" => "discharging",
        "Termination" => voltage_limit_termination(
            cycling_protocol["LowerVoltageLimit"], "below";
            tolerance = get(cycling_protocol, "VoltageTolerance", CC_VOLTAGE_TOLERANCE),
        ),
    )
end

function cc_charge_step(cycling_protocol)
    return Dict{String, Any}(
        "ControlType" => "Current",
        "CRate" => cycling_protocol["CRate"],
        "Direction" => "charging",
        "Termination" => voltage_limit_termination(
            cycling_protocol["UpperVoltageLimit"], "above";
            tolerance = get(cycling_protocol, "VoltageTolerance", CC_VOLTAGE_TOLERANCE),
        ),
    )
end

"""
Termination of the constant voltage hold of the CCCV protocol: an absolute current cutoff if "CVCurrentCutoff" is
given, otherwise a limit on the current change rate.
"""
function cv_termination(cycling_protocol)
    cutoff = get(cycling_protocol, "CVCurrentCutoff", nothing)
    if isnothing(cutoff)
        return Dict{String, Any}("Quantity" => "CurrentChange", "Value" => cycling_protocol["CurrentChangeLimit"], "Comparison" => "absolute value below")
    else
        return Dict{String, Any}("Quantity" => "Current", "Value" => cutoff, "Comparison" => "absolute value below", "Tolerance" => CV_CURRENT_CUTOFF_TOLERANCE)
    end
end


"""
Constant current protocol. Without cycles, the cell is charged or discharged until the voltage limit is reached.
With cycles, the cell alternates between charge and discharge, starting with the initial control. A cycle consists of
the initial control followed by the opposite one.
"""
function cc_to_control_steps(cycling_protocol)

    number_of_cycles = cycling_protocol["TotalNumberOfCycles"]
    initial_control = cycling_protocol["InitialControl"]

    if number_of_cycles == 0
        step = initial_control == "discharging" ? cc_discharge_step(cycling_protocol) : cc_charge_step(cycling_protocol)
        return [step]
    end

    if initial_control == "discharging"
        cycle_steps = [cc_discharge_step(cycling_protocol), cc_charge_step(cycling_protocol)]
    else
        cycle_steps = [cc_charge_step(cycling_protocol), cc_discharge_step(cycling_protocol)]
    end

    return [Dict{String, Any}("ControlType" => "Cycle", "NumberOfCycles" => number_of_cycles, "ControlSteps" => cycle_steps)]
end


"""
Constant current constant voltage protocol. The discharge part consists of a constant current discharge until the lower
voltage limit followed by a rest until the voltage change rate is below the limit. The charge part consists of a
constant current charge until the upper voltage limit followed by a constant voltage hold until the current change rate
is below the limit, or, if "CVCurrentCutoff" is given, until the current is below the cutoff. A cycle consists of the
part of the initial control followed by the opposite one.

With "EndAfterConstantVoltage" (only in a "Sequence" protocol), the protocol consists of the charge part only, once.
"""
function cccv_to_control_steps(cycling_protocol)

    charge_steps = [
        cc_charge_step(cycling_protocol),
        Dict{String, Any}(
            "ControlType" => "Voltage",
            "Value" => cycling_protocol["UpperVoltageLimit"],
            "Termination" => cv_termination(cycling_protocol),
        ),
    ]

    if get(cycling_protocol, "EndAfterConstantVoltage", false)
        if isnothing(get(cycling_protocol, "CVCurrentCutoff", nothing))
            error("A CCCV step with EndAfterConstantVoltage needs a CVCurrentCutoff.")
        end
        if cycling_protocol["InitialControl"] != "charging"
            error("A CCCV step with EndAfterConstantVoltage must have InitialControl charging.")
        end
        # Given as a cycle, so that the cycle counting is the same as for the other CCCV protocols
        return [Dict{String, Any}("ControlType" => "Cycle", "NumberOfCycles" => 1, "ControlSteps" => charge_steps)]
    end

    if !(get(cycling_protocol, "DRate", 0.0) > 0)
        error("A CCCV protocol needs a positive DRate, unless it ends after its constant-voltage phase (EndAfterConstantVoltage).")
    end

    discharge_steps = [
        cc_discharge_step(cycling_protocol),
        Dict{String, Any}(
            "ControlType" => "Rest",
            "Termination" => Dict{String, Any}("Quantity" => "VoltageChange", "Value" => cycling_protocol["VoltageChangeLimit"], "Comparison" => "absolute value below"),
        ),
    ]

    if cycling_protocol["InitialControl"] == "discharging"
        cycle_steps = [discharge_steps; charge_steps]
    else
        cycle_steps = [charge_steps; discharge_steps]
    end

    return [Dict{String, Any}("ControlType" => "Cycle", "NumberOfCycles" => cycling_protocol["TotalNumberOfCycles"], "ControlSteps" => cycle_steps)]
end


"""
The current is given by a user function of time and voltage, until the end of the simulation.
"""
function function_to_control_steps(cycling_protocol)

    step = Dict{String, Any}("ControlType" => "CurrentFunction", "FunctionName" => cycling_protocol["FunctionName"])

    if haskey(cycling_protocol, "FilePath")
        step["FilePath"] = cycling_protocol["FilePath"]
    end

    return [step]
end


"""
The current is interpolated from the time series, until the end of the simulation. The voltage limits are enforced by
switching to voltage control.
"""
function input_current_series_to_control_steps(cycling_protocol)

    step = Dict{String, Any}(
        "ControlType" => "CurrentSeries",
        "Times" => cycling_protocol["Times"],
        "Currents" => cycling_protocol["Currents"],
        "LowerVoltageLimit" => cycling_protocol["LowerVoltageLimit"],
        "UpperVoltageLimit" => cycling_protocol["UpperVoltageLimit"],
    )

    return [step]
end


function positive_duration(protocol)
    duration = protocol["Duration"]
    # A step ends at the earliest after its first time step, so a step without time would still take one.
    if !(duration > 0)
        error("The Duration of a $(protocol["Protocol"]) step must be positive, got $duration.")
    end
    return duration
end

"""
Zero current during "Duration".
"""
function rest_step(cycling_protocol)
    return Dict{String, Any}(
        "ControlType" => "Rest",
        "Termination" => Dict{String, Any}("Quantity" => "Time", "Value" => positive_duration(cycling_protocol)),
    )
end


"""
	add_duration(control_steps, duration)

Limit the control steps of a protocol to `duration`: they end after the duration unless they have terminated before.
A single step gets a time termination. Several steps are given as a cycle with the duration (see ControlProtocol), so
that the duration covers all of them.
"""
function add_duration(control_steps, duration)

    if length(control_steps) == 1 && control_steps[1]["ControlType"] != "Cycle"
        step = copy(control_steps[1])
        termination = step["Termination"]
        terminations = termination isa AbstractVector ? collect(Any, termination) : Any[termination]
        push!(terminations, Dict{String, Any}("Quantity" => "Time", "Value" => duration))
        step["Termination"] = terminations
        return [step]
    elseif length(control_steps) == 1
        cycle = copy(control_steps[1])
        cycle["Duration"] = duration
        return [cycle]
    else
        return [Dict{String, Any}("ControlType" => "Cycle", "NumberOfCycles" => 1, "Duration" => duration, "ControlSteps" => control_steps)]
    end

end


"""
Sequence protocol: the "CC", "CCCV" and "Rest" protocols given in "Steps" are run one after the other. Each step is a
dictionary with the keys of its protocol. A "CC" step runs without cycles and a "CCCV" step runs one cycle, unless
"TotalNumberOfCycles" is given. "CC" and "CCCV" steps can be limited by a "Duration", which covers the whole step.
"""
function sequence_to_control_steps(cycling_protocol)

    control_steps = Any[]

    for step in cycling_protocol["Steps"]
        append!(control_steps, sequence_step_to_control_steps(step))
    end

    return control_steps
end

"""
	sequence_step_to_control_steps(step)

Control steps of one step of a "Sequence" protocol, see sequence_to_control_steps. The control steps of the sequence
are those of its steps, one after the other.
"""
function sequence_step_to_control_steps(step)

    step_protocol = step["Protocol"]

    if step_protocol == "Rest"
        return Any[rest_step(step)]
    elseif step_protocol == "CC"
        steps = cc_to_control_steps(merge(Dict{String, Any}("TotalNumberOfCycles" => 0), step))
    elseif step_protocol == "CCCV"
        steps = cccv_to_control_steps(merge(Dict{String, Any}("TotalNumberOfCycles" => 1), step))
    else
        error("Sequence step protocol $step_protocol not recognized.")
    end

    if !isnothing(get(step, "Duration", nothing))
        steps = add_duration(steps, positive_duration(step))
    end

    return steps
end
