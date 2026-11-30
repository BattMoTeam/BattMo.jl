using BattMo, Jutul
using Test

@testset "direct linear solver" begin
    # The "Direct" method and Jutul's own solver selection, as for adjoints, use KLU for P2D and UMFPACK for P4D.
    for (settings_set, cell_set, solver_type) in (("p2d", "chen_2020", KLUSolver), ("p4d_pouch", "xu_2015", LUSolver))
        cell_parameters = load_cell_parameters(; from_default_set = cell_set)
        cycling_protocol = load_cycling_protocol(; from_default_set = "cc_discharge")
        model_settings = load_model_settings(; from_default_set = settings_set)
        simulation_settings = load_simulation_settings(; from_default_set = settings_set)
        sim = Simulation(LithiumIonBattery(; model_settings), cell_parameters, cycling_protocol; simulation_settings)
        multimodel = sim.model.multimodel

        @test Jutul.select_linear_solver(multimodel; mode = :adjoint, rtol = 1.0e-6) isa solver_type
        linear_solver = BattMo.battery_linsolve(multimodel, Dict{String, Any}("Method" => "Direct", "MaxSize" => 1000))
        @test linear_solver isa solver_type
        @test linear_solver.max_size == 1000
    end
end

@testset "particle Schur solver" begin
    # The default for P4D models with full particle diffusion; P2D keeps the direct solver.
    for (settings_set, method) in (("p2d", "Direct"), ("p4d_pouch", "ParticleSchur"), ("p4d_cylindrical", "ParticleSchur"))
        model = LithiumIonBattery(; model_settings = load_model_settings(; from_default_set = settings_set))
        @test BattMo.get_default_solver_settings(model)["LinearSolver"]["Method"] == method
    end

    # A small pouch with SEI, whose unknowns are eliminated with the particle unknowns, gives the steps and voltages of
    # the direct solver.
    cell_parameters = load_cell_parameters(; from_default_set = "xu_2015")
    cell_parameters["NegativeElectrode"]["Interphase"] = load_cell_parameters(; from_default_set = "chen_2020")["NegativeElectrode"]["Interphase"]
    model_settings = load_model_settings(; from_default_set = "p4d_pouch")
    model_settings["SEIModel"] = "Bolay"
    simulation_settings = load_simulation_settings(; from_default_set = "p4d_pouch")
    simulation_settings["ElectrodeWidthGridPoints"] = 6
    simulation_settings["ElectrodeLengthGridPoints"] = 6
    cycling_protocol = load_cycling_protocol(; from_default_set = "cc_discharge")
    simulation() = Simulation(LithiumIonBattery(; model_settings), cell_parameters, cycling_protocol; simulation_settings)

    schur = solve(simulation(); info_level = -1)
    direct = solve(simulation(); solver_settings = load_solver_settings(; from_default_set = "direct"), info_level = -1)
    @test schur.jutul_output.solver_configuration[:linear_solver] isa ParticleSchurSolver
    @test direct.jutul_output.solver_configuration[:linear_solver] isa LUSolver
    @test schur.time_series["Time"] == direct.time_series["Time"]
    @test maximum(abs.(schur.time_series["Voltage"] - direct.time_series["Voltage"])) < 1.0e-5
end
