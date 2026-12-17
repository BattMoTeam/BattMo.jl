using BattMo
using Jutul: report_timesteps
using Test

function control_voltage(output)
    return [only(state[:Control][:ElectricPotential]) for state in output.jutul_output.states]
end

function control_current(output)
    return [only(state[:Control][:Current]) for state in output.jutul_output.states]
end

# Index (starting at one) of the step of the sequence protocol that each state is in. The control steps of a sequence
# are those of its steps, one after the other (see BattMo.sequence_step_to_control_steps). A state past the last
# control step, after the end of the experiment, gets length(Steps) + 1.
function sequence_step_index(output, cycling_protocol)
    number_of_control_steps = [length(BattMo.unfold_control_steps(BattMo.sequence_step_to_control_steps(step))) for step in cycling_protocol["Steps"]]
    last_control_step = cumsum(number_of_control_steps)
    return [searchsortedfirst(last_control_step, state[:Control][:Controller].step_count + 1) for state in output.jutul_output.states]
end

function control_controller(output)
    return [state[:Control][:Controller] for state in output.jutul_output.states]
end

@testset "Rest protocol" begin
    cell_parameters = load_cell_parameters(; from_default_set = "chen_2020")
    model_settings = load_model_settings(; from_default_set = "p2d")
    simulation_settings = load_simulation_settings(; from_default_set = "p2d")
    simulation_settings["TimeStepDuration"] = 50

    model = LithiumIonBattery(; model_settings)
    cycling_protocol = CyclingProtocol(
        Dict(
            "Protocol" => "Rest",
            "InitialStateOfCharge" => 0.5,
            "Duration" => 100.0,
        )
    )

    output = solve(Simulation(model, cell_parameters, cycling_protocol; simulation_settings); info_level = -1)

    @test output.time_series["Time"][end] > 0.0
    @test all(abs.(output.time_series["Current"]) .< 1.0e-8)
end

@testset "Sequence Rest steps use global controller time and local step start time" begin
    cell_parameters = load_cell_parameters(; from_default_set = "chen_2020")
    model_settings = load_model_settings(; from_default_set = "p2d")
    delete!(model_settings, "RampUp")
    simulation_settings = load_simulation_settings(; from_default_set = "p2d")
    simulation_settings["TimeStepDuration"] = 10.0

    model = LithiumIonBattery(; model_settings)
    cycling_protocol = CyclingProtocol(
        Dict(
            "Protocol" => "Sequence",
            "InitialStateOfCharge" => 0.5,
            "Steps" => [
                Dict("Protocol" => "Rest", "Duration" => 20.0),
                Dict("Protocol" => "Rest", "Duration" => 30.0),
                Dict("Protocol" => "Rest", "Duration" => 40.0),
            ],
        )
    )

    output = solve(
        Simulation(model, cell_parameters, cycling_protocol; simulation_settings);
        info_level = -1,
        expand_substates = true,
    )

    controllers = control_controller(output)
    step_index = sequence_step_index(output, cycling_protocol)
    report_time = cumsum(report_timesteps(output.jutul_output.reports; ministeps = true))

    @test length(controllers) == length(report_time)
    @test sort(unique(step_index)) == [1, 2, 3]

    for k in 1:3
        indices = findall(==(k), step_index)
        @test !isempty(indices)
        if !isempty(indices)
            step_start = sum(cycling_protocol["Steps"][i]["Duration"] for i in 1:(k - 1); init = 0.0)
            @test all(controller -> isapprox(controller.step_start_time, step_start; atol = 1.0e-12, rtol = 0.0), controllers[indices])
            @test isapprox(controllers[indices[end]].time, report_time[indices[end]]; atol = 1.0e-12, rtol = 0.0)
            @test controllers[indices[end]].time - controllers[indices[end]].step_start_time <= cycling_protocol["Steps"][k]["Duration"] + 1.0e-12
        end
    end

    # The simulation ends at the end of the last step
    sequence_duration = sum(step["Duration"] for step in cycling_protocol["Steps"])
    @test isapprox(controllers[end].time, sequence_duration; atol = 1.0e-12, rtol = 0.0)
end

@testset "Sequence Rest advances when convergence is checked before solve" begin
    cell_parameters = load_cell_parameters(; from_default_set = "chen_2020")
    model_settings = load_model_settings(; from_default_set = "p2d")
    simulation_settings = load_simulation_settings(; from_default_set = "p2d")
    simulation_settings["TimeStepDuration"] = 50.0
    simulation_settings["RampUpSteps"] = 5

    solver_settings = load_solver_settings(; from_default_set = "direct")
    solver_settings["NonLinearSolver"]["CheckBeforeSolve"] = true
    solver_settings["NonLinearSolver"]["AlwaysUpdateSecondary"] = true

    model = LithiumIonBattery(; model_settings)
    cycling_protocol = CyclingProtocol(
        Dict(
            "Protocol" => "Sequence",
            "InitialStateOfCharge" => 0.99,
            "Steps" => [
                Dict(
                    "Protocol" => "CC",
                    "InitialControl" => "discharging",
                    "DRate" => 0.1,
                    "TotalNumberOfCycles" => 0,
                    "LowerVoltageLimit" => 4.0,
                    "UpperVoltageLimit" => 4.2,
                ),
                Dict("Protocol" => "Rest", "Duration" => 600.0),
                Dict(
                    "Protocol" => "CC",
                    "InitialControl" => "charging",
                    "CRate" => 0.1,
                    "TotalNumberOfCycles" => 0,
                    "LowerVoltageLimit" => 3.0,
                    "UpperVoltageLimit" => 4.1,
                ),
            ],
        )
    )

    output = solve(
        Simulation(model, cell_parameters, cycling_protocol; simulation_settings);
        solver_settings,
        info_level = -1,
        expand_substates = true,
    )

    controllers = control_controller(output)
    step_index = sequence_step_index(output, cycling_protocol)

    # Motivation: during a rest step, CheckBeforeSolve can accept a timestep
    # without solving because the system is already converged. The sequence
    # controller must still update global time on that accepted timestep;
    # otherwise the rest duration is never reached and later steps are skipped.
    @test 3 in step_index
    @test issorted([controller.time for controller in controllers])
    @test controllers[end].time > cycling_protocol["Steps"][2]["Duration"]

    rest = findall(==(2), step_index)
    charge = findall(==(3), step_index)
    @test !isempty(rest)
    @test !isempty(charge)
    if !isempty(rest) && !isempty(charge)
        rest_start = controllers[rest[1]].step_start_time
        rest_duration = cycling_protocol["Steps"][2]["Duration"]
        # The final stored rest state can be the state immediately before the
        # transition. The first charge state records the global time at which
        # the rest step completed in step_start_time.
        @test isapprox(controllers[charge[1]].step_start_time, rest_start + rest_duration; atol = 1.0e-12, rtol = 0.0)
    end
end

@testset "Sequence protocol with CC and Rest steps" begin
    cell_parameters = load_cell_parameters(; from_default_set = "chen_2020")
    model_settings = load_model_settings(; from_default_set = "p2d")
    simulation_settings = load_simulation_settings(; from_default_set = "p2d")
    simulation_settings["TimeStepDuration"] = 10

    model = LithiumIonBattery(; model_settings)
    cycling_protocol = CyclingProtocol(
        Dict(
            "Protocol" => "Sequence",
            "InitialStateOfCharge" => 0.99,
            "Steps" => [
                Dict(
                    "Protocol" => "CC",
                    "InitialControl" => "discharging",
                    "DRate" => 0.1,
                    "TotalNumberOfCycles" => 0,
                    "LowerVoltageLimit" => 4.0,
                    "UpperVoltageLimit" => 4.1,
                ),
                Dict(
                    "Protocol" => "Rest",
                    "Duration" => 20.0,
                ),
            ],
        )
    )

    output = solve(Simulation(model, cell_parameters, cycling_protocol; simulation_settings); info_level = -1)
    current = output.time_series["Current"]

    @test any(current .> 0.1)
    @test first(current) < maximum(current)
    @test any(abs.(current) .< 1.0e-8)
end

@testset "Sequence protocol RateCapacity overrides C-rate conversion" begin
    cell_parameters = load_cell_parameters(; from_default_set = "chen_2020")
    model_settings = load_model_settings(; from_default_set = "p2d")
    delete!(model_settings, "RampUp")
    simulation_settings = load_simulation_settings(; from_default_set = "p2d")

    model = LithiumIonBattery(; model_settings)
    cycling_protocol = CyclingProtocol(
        Dict(
            "Protocol" => "Sequence",
            "InitialStateOfCharge" => 0.5,
            "RateCapacity" => 3.0,
            "Steps" => [
                Dict(
                    "Protocol" => "CC",
                    "InitialControl" => "discharging",
                    "DRate" => 0.5,
                    "TotalNumberOfCycles" => 0,
                    "LowerVoltageLimit" => 3.0,
                    "UpperVoltageLimit" => 4.2,
                ),
                Dict(
                    "Protocol" => "CCCV",
                    "InitialControl" => "charging",
                    "CRate" => 2.0,
                    "DRate" => 0.25,
                    "TotalNumberOfCycles" => 1,
                    "LowerVoltageLimit" => 3.0,
                    "UpperVoltageLimit" => 4.2,
                    "CurrentChangeLimit" => 1.0e-4,
                    "VoltageChangeLimit" => 1.0e-4,
                ),
            ],
        )
    )

    sim = Simulation(model, cell_parameters, cycling_protocol; simulation_settings)
    protocol = sim.model.multimodel[:Control].system.protocol

    # The 0.5 C discharge, then the 2 C charge and the 0.25 C discharge of the CCCV step
    current_steps = filter(step -> step isa BattMo.CurrentStep, protocol.steps)
    @test isapprox(protocol.rated_capacity, 3.0)
    @test isapprox([BattMo.maximum_current(step, protocol.rated_capacity) for step in current_steps], [1.5, 6.0, 0.75])
    @test isapprox(only(sim.parameters[:Control][:Capacity]), 3.0)
end

@testset "Sequence protocol advances through CC discharge Rest and CC charge" begin
    cell_parameters = load_cell_parameters(; from_default_set = "chen_2020")
    model_settings = load_model_settings(; from_default_set = "p2d")
    delete!(model_settings, "RampUp")
    simulation_settings = load_simulation_settings(; from_default_set = "p2d")
    simulation_settings["TimeStepDuration"] = 20.0

    model = LithiumIonBattery(; model_settings)
    cycling_protocol = CyclingProtocol(
        Dict(
            "Protocol" => "Sequence",
            "InitialStateOfCharge" => 1.0,
            "Steps" => [
                Dict(
                    "Protocol" => "CC",
                    "InitialControl" => "discharging",
                    "DRate" => 1.0,
                    "TotalNumberOfCycles" => 0,
                    "LowerVoltageLimit" => 3.0,
                    "UpperVoltageLimit" => 4.2,
                ),
                Dict(
                    "Protocol" => "Rest",
                    "Duration" => 120.0,
                ),
                Dict(
                    "Protocol" => "CC",
                    "InitialControl" => "charging",
                    "CRate" => 1.0,
                    "TotalNumberOfCycles" => 0,
                    "LowerVoltageLimit" => 3.0,
                    "UpperVoltageLimit" => 3.8,
                ),
            ],
        )
    )

    output = solve(
        Simulation(model, cell_parameters, cycling_protocol; simulation_settings);
        info_level = -1,
        expand_substates = true,
    )

    voltage = control_voltage(output)
    current = control_current(output)
    step_index = sequence_step_index(output, cycling_protocol)

    discharge = findall(==(1), step_index)
    rest = findall(==(2), step_index)
    charge = findall(==(3), step_index)

    @test !isempty(discharge)
    @test !isempty(rest)
    @test length(rest) > 2
    @test !isempty(charge)

    if !isempty(discharge)
        @test voltage[last(discharge)] < voltage[first(discharge)]
        @test all(current[discharge] .> 0.0)
    end
    if length(rest) > 2
        rest_tail = rest[cld(length(rest), 2):end]
        @test all(abs.(current[rest_tail]) .< 1.0e-8)
        @test maximum(voltage[rest_tail]) - minimum(voltage[rest_tail]) < 0.05
    end
    if !isempty(charge)
        @test voltage[last(charge)] > voltage[first(charge)]
        @test all(current[charge[2:end]] .< 0.0)
    end
end

@testset "Sequence protocol applies ramp-up at each current-controlled step" begin
    cell_parameters = load_cell_parameters(; from_default_set = "chen_2020")
    model_settings = load_model_settings(; from_default_set = "p2d")
    simulation_settings = load_simulation_settings(; from_default_set = "p2d")
    simulation_settings["TimeStepDuration"] = 50.0
    simulation_settings["RampUpSteps"] = 3

    model = LithiumIonBattery(; model_settings)
    cycling_protocol = CyclingProtocol(
        Dict(
            "Protocol" => "Sequence",
            "InitialStateOfCharge" => 0.5,
            "Steps" => [
                Dict(
                    "Protocol" => "CC",
                    "InitialControl" => "discharging",
                    "DRate" => 0.1,
                    "TotalNumberOfCycles" => 0,
                    "LowerVoltageLimit" => 3.9,
                    "UpperVoltageLimit" => 4.1,
                ),
                Dict(
                    "Protocol" => "Rest",
                    "Duration" => 20.0,
                ),
                Dict(
                    "Protocol" => "CCCV",
                    "InitialControl" => "charging",
                    "CRate" => 1.0,
                    "DRate" => 1.0,
                    "TotalNumberOfCycles" => 1,
                    "LowerVoltageLimit" => 3.0,
                    "UpperVoltageLimit" => 4.0,
                    "CurrentChangeLimit" => 1.0e-4,
                    "VoltageChangeLimit" => 1.0e-4,
                ),
            ],
        )
    )

    sim = Simulation(model, cell_parameters, cycling_protocol; simulation_settings)
    protocol = sim.model.multimodel[:Control].system.protocol
    ramp_up_time = simulation_settings["RampUpTime"]

    # Every current, voltage and rest step ramps its target
    @test all(BattMo.has_ramp, protocol.steps)
    @test all(step -> step.ramp_up_time == ramp_up_time, protocol.steps)

    # The ramp goes from the value at the start of the step to the target of the step
    cc_step = protocol.steps[1]
    cccv_charge_step = protocol.steps[3]
    @test cc_step isa BattMo.CurrentStep && cccv_charge_step isa BattMo.CurrentStep
    controller = BattMo.initial_controller(protocol)
    for step in (cc_step, cccv_charge_step)
        controller.time = controller.step_start_time
        @test BattMo.ramped_target(step, controller, step.value, 0.0) == 0.0
        controller.time = controller.step_start_time + ramp_up_time / 2
        @test 0.0 < BattMo.ramped_target(step, controller, step.value, 0.0) < step.value
        controller.time = controller.step_start_time + ramp_up_time
        @test BattMo.ramped_target(step, controller, step.value, 0.0) == step.value
    end

    ramp_timesteps = BattMo.compute_rampup_timesteps(
        1.1 * BattMo.Constants().hour / cycling_protocol["Steps"][1]["DRate"],
        simulation_settings["TimeStepDuration"],
        simulation_settings["RampUpSteps"],
    )
    rest_ramp_timesteps = BattMo.compute_rampup_timesteps(
        cycling_protocol["Steps"][2]["Duration"],
        simulation_settings["TimeStepDuration"],
        simulation_settings["RampUpSteps"],
    )
    rest_index = length(ramp_timesteps) + 1
    next_step_index = rest_index + length(rest_ramp_timesteps)

    @test sim.time_steps[rest_index:(rest_index + simulation_settings["RampUpSteps"] - 1)] == rest_ramp_timesteps[1:simulation_settings["RampUpSteps"]]
    @test sim.time_steps[next_step_index:(next_step_index + simulation_settings["RampUpSteps"] - 1)] == ramp_timesteps[1:simulation_settings["RampUpSteps"]]
end

@testset "Sequence transition ramp is controlled by RampUp model setting" begin
    cell_parameters = load_cell_parameters(; from_default_set = "chen_2020")
    model_settings = load_model_settings(; from_default_set = "p2d")
    RampUp_setting = model_settings["RampUp"]
    delete!(model_settings, "RampUp")
    model_settings["Rampup"] = RampUp_setting
    simulation_settings = load_simulation_settings(; from_default_set = "p2d")
    simulation_settings["TimeStepDuration"] = 10.0
    simulation_settings["RampUpTime"] = 10.0
    simulation_settings["RampUpSteps"] = 3

    cycling_protocol = CyclingProtocol(
        Dict(
            "Protocol" => "Sequence",
            "InitialStateOfCharge" => 0.99,
            "Steps" => [
                Dict(
                    "Protocol" => "CC",
                    "InitialControl" => "discharging",
                    "DRate" => 0.1,
                    "TotalNumberOfCycles" => 0,
                    "LowerVoltageLimit" => 4.0,
                    "UpperVoltageLimit" => 4.1,
                ),
                Dict(
                    "Protocol" => "Rest",
                    "Duration" => 20.0,
                ),
            ],
        )
    )

    model = LithiumIonBattery(; model_settings)
    output = solve(Simulation(model, cell_parameters, cycling_protocol; simulation_settings); info_level = -1)
    step_index = sequence_step_index(output, cycling_protocol)
    transition_index = findfirst(i -> step_index[i - 1] == 1 && step_index[i] == 2, 2:length(step_index))
    current = output.time_series["Current"]

    @test transition_index !== nothing
    ramp_window = current[transition_index:min(end, transition_index + simulation_settings["RampUpSteps"] + 1)]
    @test any(0.0 .< ramp_window .< current[transition_index - 1])
    @test any(abs.(current[transition_index:end]) .< 1.0e-8)

    model_settings_without_ramp = load_model_settings(; from_default_set = "p2d")
    delete!(model_settings_without_ramp, "RampUp")
    model_without_ramp = LithiumIonBattery(; model_settings = model_settings_without_ramp)
    sim_without_ramp = Simulation(model_without_ramp, cell_parameters, cycling_protocol; simulation_settings)

    @test !any(BattMo.has_ramp, sim_without_ramp.model.multimodel[:Control].system.protocol.steps)
end

@testset "Sequence steps with a duration" begin
    cell_parameters = load_cell_parameters(; from_default_set = "chen_2020")
    model_settings = load_model_settings(; from_default_set = "p2d")
    simulation_settings = load_simulation_settings(; from_default_set = "p2d")
    solver_settings = load_solver_settings(; from_default_set = "direct")
    solver_settings["NonLinearSolver"]["MaxTimestep"] = 60.0
    model = LithiumIonBattery(; model_settings)

    function run_steps(steps; initial_soc)
        protocol = CyclingProtocol(Dict("Protocol" => "Sequence", "InitialStateOfCharge" => initial_soc, "Steps" => steps))
        output = solve(Simulation(model, cell_parameters, protocol; simulation_settings); solver_settings, info_level = -1, expand_substates = true)
        controllers = control_controller(output)
        step_index = sequence_step_index(output, protocol)
        step_start(k) = controllers[findfirst(==(k), step_index)].step_start_time
        # A step switches in the time step after the one in which its end condition is met
        voltage_at_end(k) = control_voltage(output)[findfirst(==(k + 1), step_index) - 1]
        return (; step_start, voltage_at_end)
    end
    rest = Dict("Protocol" => "Rest", "Duration" => 300.0)

    # A step of zero duration would still take a full time step.
    zero_rest = CyclingProtocol(Dict("Protocol" => "Sequence", "InitialStateOfCharge" => 0.5, "Steps" => [Dict("Protocol" => "Rest", "Duration" => 0.0)]))
    @test_throws ErrorException Simulation(model, cell_parameters, zero_rest; simulation_settings)

    # A CC discharge with a duration longer than it takes to reach its voltage limit ends at the limit, with a warning.
    limit = 3.5
    cc = Dict(
        "Protocol" => "CC",
        "InitialControl" => "discharging",
        "DRate" => 1.0,
        "LowerVoltageLimit" => limit,
        "UpperVoltageLimit" => 4.2,
        "Duration" => 3600.0,
    )
    result = @test_logs (:warn, r"reached its voltage limit") match_mode = :any run_steps([cc, rest]; initial_soc = 0.5)
    @test result.step_start(2) - result.step_start(1) < 3600.0
    @test isapprox(result.voltage_at_end(1), limit; rtol = 1.0e-3)

    # A CCCV charge with a duration shorter than its CC phase ends at the duration.
    cccv = Dict(
        "Protocol" => "CCCV",
        "InitialControl" => "charging",
        "CRate" => 1.0,
        "DRate" => 1.0,
        "LowerVoltageLimit" => 3.0,
        "UpperVoltageLimit" => 4.1,
        "CurrentChangeLimit" => 1.0e-4,
        "VoltageChangeLimit" => 1.0e-4,
        "Duration" => 600.0,
    )
    result = run_steps([cccv, rest]; initial_soc = 0.3)
    @test isapprox(result.step_start(2) - result.step_start(1), 600.0; atol = 1.0e-3)
    @test result.voltage_at_end(1) < 4.1
end

@testset "Sequence CC step ends within its VoltageTolerance band" begin
    # A 1C discharge to an empty electrode with long time steps: the voltage falls by tens of mV per time step near
    # the end, so a time step must end within a band around the limit; a wider band makes that possible.
    cell_parameters = load_cell_parameters(; from_default_set = "chen_2020")
    model_settings = load_model_settings(; from_default_set = "p2d")
    simulation_settings = load_simulation_settings(; from_default_set = "p2d")
    solver_settings = load_solver_settings(; from_default_set = "direct")
    solver_settings["NonLinearSolver"]["MaxTimestep"] = 120.0
    model = LithiumIonBattery(; model_settings)

    tolerance = 1.0e-2
    limit = 3.0
    cycling_protocol = CyclingProtocol(
        Dict(
            "Protocol" => "Sequence",
            "InitialStateOfCharge" => 0.9,
            "Steps" => [
                Dict(
                    "Protocol" => "CC",
                    "InitialControl" => "discharging",
                    "DRate" => 1.0,
                    "LowerVoltageLimit" => limit,
                    "UpperVoltageLimit" => 4.2,
                    "VoltageTolerance" => tolerance,
                ),
                # Longer than a report step, so that the report step with the end of the discharge is stored.
                Dict("Protocol" => "Rest", "Duration" => 1800.0),
            ],
        )
    )

    output = solve(
        Simulation(model, cell_parameters, cycling_protocol; simulation_settings, time_steps = fill(900.0, 8));
        solver_settings,
        info_level = -1,
        expand_substates = true,
    )

    step_index = sequence_step_index(output, cycling_protocol)
    voltage = control_voltage(output)
    discharge_end = findfirst(==(2), step_index)
    @test !isnothing(discharge_end)
    if !isnothing(discharge_end)
        @test limit * (1 - tolerance) <= voltage[discharge_end] <= limit
    end
end

@testset "Sequence cycle with a charge-only CCCV step and a fixed-charge CC step" begin
    # One cycle of the kind used for SoC-window cycling: CC-CV charge to a voltage until a current cutoff, rest,
    # discharge of a fixed charge (a CC step with a duration), rest.
    cell_parameters = load_cell_parameters(; from_default_set = "chen_2020")
    model_settings = load_model_settings(; from_default_set = "p2d")
    simulation_settings = load_simulation_settings(; from_default_set = "p2d")
    solver_settings = load_solver_settings(; from_default_set = "direct")
    solver_settings["NonLinearSolver"]["MaxTimestep"] = 30.0
    model = LithiumIonBattery(; model_settings)

    capacity = 5.0
    cutoff = capacity / 20
    discharge_rate = 1.0
    discharge_duration = 600.0
    rests = (300.0, 400.0)
    cycling_protocol = CyclingProtocol(
        Dict(
            "Protocol" => "Sequence",
            "InitialStateOfCharge" => 0.3,
            "RateCapacity" => capacity,
            "Steps" => [
                Dict(
                    "Protocol" => "CCCV",
                    "InitialControl" => "charging",
                    "CRate" => 1.0,
                    "DRate" => discharge_rate,
                    "LowerVoltageLimit" => 3.0,
                    "UpperVoltageLimit" => 3.9,
                    "CurrentChangeLimit" => 1.0e-4,
                    "VoltageChangeLimit" => 1.0e-4,
                    "CVCurrentCutoff" => cutoff,
                    "EndAfterConstantVoltage" => true,
                ),
                Dict("Protocol" => "Rest", "Duration" => rests[1]),
                Dict(
                    "Protocol" => "CC",
                    "InitialControl" => "discharging",
                    "DRate" => discharge_rate,
                    "LowerVoltageLimit" => 2.5,
                    "UpperVoltageLimit" => 4.2,
                    "Duration" => discharge_duration,
                ),
                Dict("Protocol" => "Rest", "Duration" => rests[2]),
            ],
        )
    )

    sim = Simulation(model, cell_parameters, cycling_protocol; simulation_settings)
    output = solve(sim; solver_settings, info_level = -1, expand_substates = true)

    controllers = control_controller(output)
    step_index = sequence_step_index(output, cycling_protocol)
    time = [controller.time for controller in controllers]
    current = control_current(output)
    voltage = control_voltage(output)
    @test step_index[end] == 4

    # A step switches in the time step after the one in which its end condition is met, so step k ends at the last
    # state before the first state of step k + 1.
    first_state(k) = findfirst(==(k), step_index)

    # The charge ends in its CV phase at the cutoff, without a switch to discharge.
    charge_end = first_state(2) - 1
    @test all(current[1:charge_end] .<= 1.0e-10)
    @test isapprox(voltage[charge_end], 3.9; rtol = 1.0e-3)
    @test isapprox(-current[charge_end], cutoff; rtol = 1.0e-2)

    # The CV step ends once its current is within the band around the cutoff, so that the CCCV step never goes on to
    # discharge.
    cv_controller = controllers[charge_end]
    cv_step = cv_controller.step
    @test cv_step isa BattMo.VoltageStep
    @test sim.model.multimodel[:Control].system.protocol.steps[cv_controller.step_count + 2] isa BattMo.RestStep
    function cv_state(I)
        controller = copy(cv_controller)
        controller.current = -I
        return (Controller = controller,)
    end
    @test !BattMo.get_status_on_termination_region(cv_step.termination, cv_state(1.005 * cutoff)).before_termination_region
    @test BattMo.get_status_on_termination_region(cv_step.termination, cv_state(1.02 * cutoff)).before_termination_region

    # Rest and discharge steps last their durations, and the simulation ends at the end of the last rest.
    step_start(k) = controllers[first_state(k)].step_start_time
    @test isapprox(step_start(3) - step_start(2), rests[1]; atol = 1.0e-3)
    @test isapprox(step_start(4) - step_start(3), discharge_duration; atol = 1.0e-3)
    # The output includes the states up to the end of the last rest, also those of the report step in which the
    # simulation is stopped, see ExperimentEnd.
    @test isapprox(time[end] - step_start(4), rests[2]; atol = 1.0e-3)
    @test length(output.jutul_output.reports) == length(output.jutul_output.report_indices)

    # The discharge passes a fixed charge. The ramp at its start is given back at the start of the next rest. The
    # current of each implicit time step is its end value, so the charge is a sum, not a trapezoidal integral. The sum
    # starts with the discharge, since the first rest also ramps down the current at the end of the CV phase.
    passed = sum(current[i] * (time[i] - time[i - 1]) for i in first_state(3):length(time))
    @test isapprox(passed, discharge_rate * capacity * discharge_duration; rtol = 1.0e-4)
end

@testset "Sequence CCCV step rejects invalid input" begin
    cell_parameters = load_cell_parameters(; from_default_set = "chen_2020")
    model_settings = load_model_settings(; from_default_set = "p2d")
    simulation_settings = load_simulation_settings(; from_default_set = "p2d")
    model = LithiumIonBattery(; model_settings)

    function cccv_simulation(changes; without = ())
        step = Dict(
            "Protocol" => "CCCV",
            "InitialControl" => "charging",
            "CRate" => 1.0,
            "DRate" => 1.0,
            "LowerVoltageLimit" => 3.0,
            "UpperVoltageLimit" => 3.9,
            "CurrentChangeLimit" => 1.0e-4,
            "VoltageChangeLimit" => 1.0e-4,
            "CVCurrentCutoff" => 0.25,
            "EndAfterConstantVoltage" => true,
        )
        merge!(step, changes)
        foreach(key -> delete!(step, key), without)
        protocol = CyclingProtocol(Dict("Protocol" => "Sequence", "InitialStateOfCharge" => 0.7, "Steps" => [step]))
        return Simulation(model, cell_parameters, protocol; simulation_settings)
    end

    @test cccv_simulation(Dict()) isa Simulation
    # A CCCV step that starts with a discharge is in its discharge phase from the start, so it would end after its
    # first time step.
    @test_throws ErrorException cccv_simulation(Dict("InitialControl" => "discharging"))
    @test_throws ErrorException cccv_simulation(Dict("CVCurrentCutoff" => nothing))
    # A charge-only step never discharges, so it needs no DRate; a step that goes on to discharge needs a positive one.
    @test cccv_simulation(Dict(); without = ("DRate",)) isa Simulation
    @test cccv_simulation(Dict("DRate" => 0.0)) isa Simulation
    @test_throws ErrorException cccv_simulation(Dict("EndAfterConstantVoltage" => false); without = ("DRate",))
    @test_throws ErrorException cccv_simulation(Dict("EndAfterConstantVoltage" => false, "DRate" => 0.0))
end

@testset "Sequence output ends with the state that ends its last step" begin
    cell_parameters = load_cell_parameters(; from_default_set = "chen_2020")
    model = LithiumIonBattery()
    discharge = Dict(
        "Protocol" => "CC",
        "InitialControl" => "discharging",
        "DRate" => 1.0,
        "TotalNumberOfCycles" => 0,
        "LowerVoltageLimit" => 3.0,
        "UpperVoltageLimit" => 4.2,
    )
    sequence(steps) = CyclingProtocol(Dict("Protocol" => "Sequence", "InitialStateOfCharge" => 1.0, "Steps" => steps))

    # The state that ends the last step (within its termination region) is the last one output, also when the step
    # ends within a report step.
    protocol = sequence([discharge])
    output = solve(Simulation(model, cell_parameters, protocol); info_level = -1)
    @test sequence_step_index(output, protocol)[end] == 1
    @test length(output.jutul_output.states) == length(output.jutul_output.reports)
    @test isapprox(control_voltage(output)[end], 3.0; rtol = 1.0e-3)

    # A rest much shorter than a report step, which ends in the same report step as the discharge before it.
    rest = Dict("Protocol" => "Rest", "Duration" => 1.0)
    protocol = sequence([discharge, rest])
    output = solve(Simulation(model, cell_parameters, protocol); info_level = -1, expand_substates = true)
    step_index = sequence_step_index(output, protocol)
    controllers = control_controller(output)
    @test step_index[end] == 2
    rest_start = controllers[findfirst(==(2), step_index)].step_start_time
    @test isapprox(controllers[end].time - rest_start, rest["Duration"]; atol = 1.0e-3)
end
