using BattMo
using Test

cccv_test_protocol(; kwargs...) = CyclingProtocol(
    merge(
        Dict{String, Any}(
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
        Dict{String, Any}(String(key) => value for (key, value) in kwargs),
    )
)

@testset "CCCV switch ramp-up" begin
    control_steps = cycling_protocol_to_control_steps(cccv_test_protocol())

    # The previous converged state is in the termination region of the CC charge (the upper voltage limit 4.0 V with
    # a relative tolerance of 1e-4) and the current state is past it, so the control switches to the CV step.
    function switch_to_cv(protocol)
        controller0 = BattMo.initial_controller(protocol)
        controller0.voltage = 4.0003
        controller0.current = -1.0
        state0 = (Controller = controller0, ElectricPotential = [4.0003], Current = [-1.0])
        state = (Controller = copy(controller0), ElectricPotential = [4.01], Current = [-0.8])
        BattMo.update_controller!(state, state0, protocol, 10.0)
        return state, state0
    end

    protocol = BattMo.ControlProtocol(control_steps, 0.5; capacity = 1.0, use_ramp_up = true, ramp_up_time = 100.0)
    state, state0 = switch_to_cv(protocol)
    controller = state.Controller

    @test controller.step isa BattMo.VoltageStep
    @test controller.step_count == 1
    @test controller.step_start_voltage ≈ 4.0003
    @test BattMo.ramp_is_active(controller.step, controller)

    # The voltage target is ramped from the voltage at the switch to the voltage of the CV step
    @test controller.target_is_voltage
    @test 4.0 < controller.target < 4.0003

    controller.time = controller.step_start_time
    BattMo.update_control_target!(state, state0, controller.step)
    @test controller.target ≈ 4.0003

    controller.time = controller.step_start_time + 100.0
    BattMo.update_control_target!(state, state0, controller.step)
    @test !BattMo.ramp_is_active(controller.step, controller)
    @test controller.target == 4.0

    # Without ramp-up, the target is the voltage of the CV step at once
    protocol = BattMo.ControlProtocol(control_steps, 0.5; capacity = 1.0, use_ramp_up = false)
    state, _ = switch_to_cv(protocol)
    @test state.Controller.step isa BattMo.VoltageStep
    @test state.Controller.target == 4.0
end

@testset "CCCV CVCurrentCutoff" begin
    control_steps = cycling_protocol_to_control_steps(cccv_test_protocol(; CVCurrentCutoff = 0.05))
    protocol = BattMo.ControlProtocol(control_steps, 0.5; capacity = 1.0)
    cv_step = protocol.steps[2]
    @test cv_step isa BattMo.VoltageStep
    @test cv_step.termination isa BattMo.CurrentTermination

    # The CV step terminates when the absolute current falls below the cutoff, within a relative tolerance of 1e-2
    function cv_state(current)
        controller = BattMo.initial_controller(protocol)
        controller.current = current
        return (Controller = controller,)
    end

    before = BattMo.get_status_on_termination_region(cv_step.termination, cv_state(-0.06))
    @test before.before_termination_region
    @test !before.after_termination_region

    after = BattMo.get_status_on_termination_region(cv_step.termination, cv_state(-0.04))
    @test !after.before_termination_region
    @test after.after_termination_region
end

@testset "CC without ramp-up keeps one small initial timestep" begin
    cell_parameters = load_cell_parameters(; from_default_set = "chen_2020")
    model_settings = load_model_settings(; from_default_set = "p2d")
    delete!(model_settings, "RampUp")
    simulation_settings = load_simulation_settings(; from_default_set = "p2d")
    simulation_settings["TimeStepDuration"] = 50.0

    model = LithiumIonBattery(; model_settings)
    cycling_protocol = CyclingProtocol(
        Dict(
            "Protocol" => "CC",
            "InitialStateOfCharge" => 0.5,
            "InitialControl" => "discharging",
            "DRate" => 0.1,
            "TotalNumberOfCycles" => 0,
            "LowerVoltageLimit" => 3.9,
            "UpperVoltageLimit" => 4.1,
        )
    )

    sim = Simulation(model, cell_parameters, cycling_protocol; simulation_settings)

    @test sim.time_steps[1] == simulation_settings["TimeStepDuration"] / 2
    @test sim.time_steps[2] == simulation_settings["TimeStepDuration"]
end

@testset "Crate" begin
    ############################
    # cc_discharge

    cell_parameters = load_cell_parameters(; from_default_set = "chen_2020")
    cycling_protocol = load_cycling_protocol(; from_default_set = "cc_discharge")
    model_settings = load_model_settings(; from_default_set = "p2d")
    simulation_settings = load_simulation_settings(; from_default_set = "p2d")

    model_setup = LithiumIonBattery(; model_settings)

    cycling_protocol["DRate"] = 1

    sim = Simulation(model_setup, cell_parameters, cycling_protocol; simulation_settings)
    output = solve(sim)

    time_series = output.time_series

    I_1 = time_series["Current"]

    @test I_1[2] ≈ 2.2957366076223953 atol = 1.0e-1

    cycling_protocol["DRate"] = 2

    sim = Simulation(model_setup, cell_parameters, cycling_protocol; simulation_settings)
    output = solve(sim)

    time_series = output.time_series

    I_2 = time_series["Current"]

    @test I_2[2] ≈ I_1[2] * 2 atol = 1.0e-2


    ############################
    # cc_charge

    cycling_protocol = load_cycling_protocol(; from_default_set = "cc_charge")
    cycling_protocol["CRate"] = 1
    sim = Simulation(model_setup, cell_parameters, cycling_protocol; simulation_settings)
    output = solve(sim)
    time_series = output.time_series

    I_1 = time_series["Current"]

    @test I_1[2] ≈ -2.2957366076223953 atol = 1.0e-1

    cycling_protocol["CRate"] = 2
    sim = Simulation(model_setup, cell_parameters, cycling_protocol; simulation_settings)
    output = solve(sim)
    time_series = output.time_series

    I_2 = time_series["Current"]

    @test I_2[2] ≈ I_1[2] * 2 atol = 1.0e-2

    ############################
    # constant_current_cycling

    cycling_protocol = load_cycling_protocol(; from_default_set = "cc_cycling")
    cycling_protocol["CRate"] = 1
    cycling_protocol["DRate"] = 1
    cycling_protocol["InitialControl"] = "charging"
    sim = Simulation(model_setup, cell_parameters, cycling_protocol; simulation_settings)
    output = solve(sim)
    time_series = output.time_series

    I_1 = time_series["Current"]

    # The first states resolve the current ramp up, index 6 is the first state after it
    @test I_1[6] ≈ -5.090421803494574 atol = 1.0e-1
    @test maximum(I_1) ≈ 5.090421803494574 atol = 1.0e-1

    cycling_protocol["CRate"] = 2
    cycling_protocol["DRate"] = 2
    sim = Simulation(model_setup, cell_parameters, cycling_protocol; simulation_settings)
    output = solve(sim)
    time_series = output.time_series

    I_2 = time_series["Current"]

    @test I_2[6] ≈ I_1[6] * 2 atol = 1.0e-2
    @test maximum(I_2) ≈ maximum(I_1) * 2 atol = 1.0e-2


    ############################
    # cccv

    cycling_protocol = load_cycling_protocol(; from_default_set = "cccv")
    cycling_protocol["CRate"] = 1
    cycling_protocol["DRate"] = 1
    cycling_protocol["InitialControl"] = "charging"
    sim = Simulation(model_setup, cell_parameters, cycling_protocol; simulation_settings)
    output = solve(sim)
    time_series = output.time_series


    I_1 = time_series["Current"]

    # The first states resolve the current ramp up, index 6 is the first state after it
    @test I_1[6] ≈ -5.090421803494574 atol = 1.0e-1
    @test maximum(I_1) ≈ 5.090421803494574 atol = 1.0e-1

    cycling_protocol["CRate"] = 2
    cycling_protocol["DRate"] = 2
    sim = Simulation(model_setup, cell_parameters, cycling_protocol; simulation_settings)
    output = solve(sim)
    time_series = output.time_series

    I_2 = time_series["Current"]

    @test I_2[6] ≈ I_1[6] * 2 atol = 1.0e-2
    @test maximum(I_2) ≈ maximum(I_1) * 2 atol = 1.0e-2
end


@testset "defaults" begin
    ############################
    # cc_discharge

    cell_parameters = load_cell_parameters(; from_default_set = "chen_2020")
    cycling_protocol = load_cycling_protocol(; from_default_set = "cc_discharge")
    model_settings = load_model_settings(; from_default_set = "p2d")
    simulation_settings = load_simulation_settings(; from_default_set = "p2d")

    model_setup = LithiumIonBattery(; model_settings)

    cycling_protocol["DRate"] = 1

    sim = Simulation(model_setup, cell_parameters, cycling_protocol; simulation_settings)
    output = solve(sim)

    time_series = output.time_series
    states = output.states

    I = time_series["Current"]
    V = time_series["Voltage"]

    c_pe = states["PositiveElectrode"]["ActiveMaterial"]["SurfaceConcentration"]

    @test length(I) ≈ 74 atol = 0
    @test I[2] ≈ 2.2957366076223953 atol = 1.0e-1
    @test V[2] ≈ 4.052549590713088 atol = 1.0e-1
    @test I[50] ≈ 5.090421803494574 atol = 1.0e-1
    @test V[50] ≈ 3.387878052062845 atol = 1.0e-1
    @test I[end] ≈ 5.090421803494574 atol = 1.0e-1
    @test V[end] ≈ 2.399796168504992 atol = 1.0e-1

    @test c_pe[2, 23] ≈ 18084.221948561288 atol = 1.0e-1
    # The experiment ends anywhere in the termination region of the voltage limit (see experiment_has_ended)
    @test c_pe[end, 23] ≈ 57595.21288855387 rtol = 1.0e-4


    cell_parameters = load_cell_parameters(; from_default_set = "xu_2015")


    sim = Simulation(model_setup, cell_parameters, cycling_protocol; simulation_settings)
    output = solve(sim)

    time_series = output.time_series
    states = output.states

    I = time_series["Current"]
    V = time_series["Voltage"]

    c_pe = states["PositiveElectrode"]["ActiveMaterial"]["SurfaceConcentration"]

    @test length(I) ≈ 67 atol = 0
    @test I[2] ≈ 0.06995247074831962 atol = 1.0e-1
    @test V[2] ≈ 3.274161650306443 atol = 1.0e-1
    @test I[50] ≈ 0.15510820410462878 atol = 1.0e-1
    @test V[50] ≈ 2.970719407727666 atol = 1.0e-1
    @test I[end] ≈ 0.15510820410462878 atol = 1.0e-1
    @test V[end] ≈ 2.4828541359956477 atol = 1.0e-1

    @test c_pe[2, 23] ≈ 4136.663569002932 atol = 1.0e-1
    @test c_pe[end, 23] ≈ 23860.002648515187 atol = 1.0e-1
end
