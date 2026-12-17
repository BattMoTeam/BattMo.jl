using BattMo
using Jutul
using Test

function metrics_test_controller(protocol; time, cycle_count = 0)
    controller = BattMo.initial_controller(protocol)
    controller.time = time
    controller.cycle_count = cycle_count
    return controller
end

metrics_test_current(time, voltage) = 2.0


@testset "capacity calculation" begin
    cell_parameters = load_cell_parameters(; from_default_set = "chen_2020")
    cycling_protocol = load_cycling_protocol(; from_default_set = "cccv")

    ms = load_model_settings(; from_default_set = "p2d")
    delete!(ms, "RampUp")
    model_setup = LithiumIonBattery(; model_settings = ms)

    sim = Simulation(model_setup, cell_parameters, cycling_protocol)

    output = solve(sim)

    cumulative_capacity = output.time_series["CumulativeCapacity"]
    net_capacity = output.time_series["NetCapacity"]
    discharge_capacity = output.metrics["DischargeCapacity"]
    charge_capacity = output.metrics["ChargeCapacity"]

    @test length(cumulative_capacity) ≈ 773 atol = 1
    @test length(net_capacity) ≈ 773 atol = 1
    @test cumulative_capacity[5] ≈ 0.2828012113052541 atol = 1.0e-1
    @test cumulative_capacity[end - 5] ≈ 23.041417830290328 atol = 1.0e-1
    @test net_capacity[5] ≈ 0.2828012113052541 atol = 1.0e-1
    @test net_capacity[end - 5] ≈ 0.5587215315225628 atol = 1.0e-1

    @test length(discharge_capacity) ≈ 3 atol = 1
    @test length(charge_capacity) ≈ 3 atol = 1
    @test discharge_capacity[1] ≈ 3.6764157469683036 atol = 1.0e-1
    @test discharge_capacity[2] ≈ 3.6764157469683036 atol = 1.0e-1
    @test charge_capacity[1] ≈ 4.237077101465274 atol = 1.0e-1
    @test charge_capacity[2] ≈ 3.6936471729205147 atol = 1.0e-1
end

@testset "Empty and noncycling output metrics" begin
    failed_report = (; ministeps = [(; success = false)])
    empty_output = (; states = Dict{Symbol, Any}[], reports = [failed_report])
    @test isempty(get_output_metrics(empty_output))
    @test isempty(get_output_metrics(empty_output; metrics = String[]))
    @test_throws "Metric \"DischargeCapacity\" is not available. Available metrics are: none" get_output_metrics(
        empty_output; metrics = ["DischargeCapacity"],
    )
    @test isempty(empty_output.states)
    @test empty_output.reports == [failed_report]

    # Protocols without cycles have their metrics computed over the whole simulation, with no cycle index
    series = Dict("ControlType" => "CurrentSeries", "Times" => [0.0, 10.0], "Currents" => [2.0, 2.0])
    func = Dict("ControlType" => "CurrentFunction", "FunctionName" => "metrics_test_current")
    times = [0.0, 1.0, 2.0]
    currents = [2.0, 2.0, -2.0]
    hour = Jutul.si_unit("hour")
    for step in (series, func)
        protocol = BattMo.ControlProtocol([step], 0.5; capacity = 1.0)
        states = [
            Dict(
                    :Control => Dict(
                        :Controller => metrics_test_controller(protocol; time),
                        :Current => [current], :ElectricPotential => [3.0],
                    ),
                ) for (time, current) in zip(times, currents)
        ]
        output = (; states)
        all_metrics = get_output_metrics(output)
        @test isempty(all_metrics["CycleIndex"])
        # 1 s of discharge at 2 A followed by 1 s of charge at 2 A, at 3 V
        @test all_metrics["DischargeCapacity"] ≈ [2.0 / hour] atol = 1.0e-12 rtol = 0
        @test all_metrics["ChargeCapacity"] ≈ [2.0 / hour] atol = 1.0e-12 rtol = 0
        @test all_metrics["DischargeEnergy"] ≈ [6.0 / hour] atol = 1.0e-12 rtol = 0
        @test all_metrics["ChargeEnergy"] ≈ [6.0 / hour] atol = 1.0e-12 rtol = 0
        @test all_metrics["RoundTripEfficiency"] ≈ [100.0]
        # Without any charging the round trip efficiency is undefined
        discharge_only = (; states = [states[1], states[2]])
        @test isnan(only(get_output_metrics(discharge_only)["RoundTripEfficiency"]))
        @test isempty(get_output_metrics(output; metrics = String[]))
        @test Set(keys(get_output_metrics(output; metrics = ["DischargeCapacity"]))) == Set(["DischargeCapacity"])
    end
end

@testset "Requested cycling output metrics" begin
    # One complete cycle followed by the first state of the next cycle.
    protocol = BattMo.ControlProtocol(
        [
            Dict(
                "ControlType" => "Cycle", "NumberOfCycles" => 3, "ControlSteps" => [
                    Dict("ControlType" => "Current", "Value" => 2.0, "Direction" => "discharging", "Termination" => Dict("Quantity" => "Time", "Value" => 2.0)),
                    Dict("ControlType" => "Current", "Value" => 2.0, "Direction" => "charging", "Termination" => Dict("Quantity" => "Time", "Value" => 2.0)),
                ],
            ),
        ], 0.5; capacity = 1.0
    )
    # As in a simulation output, the initial state is not included and each state carries the current applied over the
    # time step ending at that state: 2 s of discharge at 2 A, then 2 s of charge at 2 A.
    times = [1.0, 2.0, 3.0, 4.0, 5.0]
    currents = [2.0, 2.0, -2.0, -2.0, 0.0]
    cycles = [1, 1, 1, 1, 2]
    states = [
        Dict(
                :Control => Dict(
                    :Controller => metrics_test_controller(protocol; time, cycle_count = cycle),
                    :Current => [current], :ElectricPotential => [3.0],
                ),
            ) for (time, current, cycle) in zip(times, currents, cycles)
    ]
    output = (; states)
    hour = Jutul.si_unit("hour")
    all_metrics = get_output_metrics(output)
    @test all_metrics["CycleIndex"] == [1]
    @test all_metrics["DischargeCapacity"] ≈ [4.0 / hour] atol = 1.0e-12 rtol = 0
    @test all_metrics["ChargeCapacity"] ≈ [4.0 / hour] atol = 1.0e-12 rtol = 0
    @test all_metrics["DischargeEnergy"] ≈ [12.0 / hour] atol = 1.0e-12 rtol = 0
    @test all_metrics["ChargeEnergy"] ≈ [12.0 / hour] atol = 1.0e-12 rtol = 0
    @test all_metrics["RoundTripEfficiency"] ≈ [100.0]

    selected = get_output_metrics(output; metrics = ["CycleIndex", "DischargeCapacity"])
    @test Set(keys(selected)) == Set(["CycleIndex", "DischargeCapacity"])
    @test selected["CycleIndex"] == [1]
    @test selected["DischargeCapacity"] ≈ [4.0 / hour] atol = 1.0e-12 rtol = 0
    @test isempty(get_output_metrics(output; metrics = String[]))
    @test_throws "Metric \"UnknownMetric\" is not available." get_output_metrics(
        output; metrics = ["DischargeCapacity", "UnknownMetric"],
    )
end

@testset "P2D output states are padded to the electrolyte grid" begin
    # Electrode fields are placed in the electrolyte cells and padded with NaN outside their
    # electrode; particle fields have the radial position as last dimension.
    protocol = CyclingProtocol(
        Dict(
            "Protocol" => "InputCurrentSeries",
            "Times" => [0.0, 10.0, 20.0],
            "Currents" => [2.0, 2.0, 2.0],
            "LowerVoltageLimit" => 2.4,
            "UpperVoltageLimit" => 4.3,
            "InitialStateOfCharge" => 0.5,
        )
    )
    cell_parameters = load_cell_parameters(; from_default_set = "chen_2020")
    model_settings = load_model_settings(; from_default_set = "p2d")
    output = solve(Simulation(LithiumIonBattery(; model_settings), cell_parameters, protocol); info_level = -1)
    first_state = first(output.jutul_output.states)
    last_state = last(output.jutul_output.states)
    nt = length(output.jutul_output.states)
    electrolyte_cells = length(first_state[:Electrolyte][:ElectrolyteConcentration])
    negative_cells = 1:length(first_state[:NegativeElectrodeActiveMaterial][:SurfaceConcentration])
    positive_cells = (electrolyte_cells - length(first_state[:PositiveElectrodeActiveMaterial][:SurfaceConcentration]) + 1):electrolyte_cells

    surface = output.states["NegativeElectrode"]["ActiveMaterial"]["SurfaceConcentration"]
    @test size(surface) == (nt, electrolyte_cells)
    @test all(isnan, surface[:, (last(negative_cells) + 1):end])
    @test surface[end, negative_cells] == last_state[:NegativeElectrodeActiveMaterial][:SurfaceConcentration]

    particles = output.states["PositiveElectrode"]["ActiveMaterial"]["ParticleConcentration"]
    radial_cells = size(first_state[:PositiveElectrodeActiveMaterial][:ParticleConcentration], 1)
    @test size(particles) == (nt, electrolyte_cells, radial_cells)
    @test all(isnan, particles[:, 1:(first(positive_cells) - 1), :])
    @test particles[end, positive_cells, :] == transpose(last_state[:PositiveElectrodeActiveMaterial][:ParticleConcentration])
end
