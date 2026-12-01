using BattMo, Jutul, Test
using KernelAbstractions: CPU

# Simulations through Jutul's device code path on the KernelAbstractions CPU backend: the models and the
# storage are adapted as for a GPU, and the per-cell loops run as on a device. Runs without a GPU.

function device_test_simulation(; framework = "p2d", cell = "chen_2020", protocol = "cc_discharge", sei = false, flow = "GeneralAD")
    cell_parameters = load_cell_parameters(; from_default_set = cell)
    cycling_protocol = protocol isa CyclingProtocol ? protocol : load_cycling_protocol(; from_default_set = protocol)
    protocol == "cccv" && (cycling_protocol["TotalNumberOfCycles"] = 1)
    model_settings = load_model_settings(; from_default_set = framework)
    model_settings["PotentialFlowDiscretization"] = flow
    sei && (model_settings["SEIModel"] = "Bolay")
    simulation_settings = load_simulation_settings(; from_default_set = framework)
    if framework == "p4d_pouch"
        simulation_settings["ElectrodeWidthGridPoints"] = 6
        simulation_settings["ElectrodeLengthGridPoints"] = 6
    end
    return Simulation(LithiumIonBattery(; model_settings), cell_parameters, cycling_protocol; simulation_settings)
end

function sequence_protocol()
    return CyclingProtocol(
        Dict(
            "Protocol" => "Sequence",
            "InitialStateOfCharge" => 0.99,
            "Steps" => [
                Dict(
                    "Protocol" => "CC", "InitialControl" => "discharging", "DRate" => 1.0, "TotalNumberOfCycles" => 0,
                    "LowerVoltageLimit" => 3.9, "UpperVoltageLimit" => 4.2,
                ),
                Dict("Protocol" => "Rest", "Duration" => 300.0),
                Dict(
                    "Protocol" => "CCCV", "InitialControl" => "charging", "CRate" => 1.0, "DRate" => 1.0,
                    "TotalNumberOfCycles" => 1, "LowerVoltageLimit" => 3.9, "UpperVoltageLimit" => 4.1,
                    "CurrentChangeLimit" => 1.0e-4, "VoltageChangeLimit" => 1.0e-4,
                ),
            ],
        ),
    )
end

direct_solver_settings() = load_solver_settings(; from_default_set = "direct")

function run_summary(states, reports)
    stats = Jutul.report_stats(reports)
    voltage = [only(state[:Control][:ElectricPotential]) for state in states]
    return (voltage = voltage, steps = stats.ministeps, newtons = stats.newtons)
end

run_summary(output) = run_summary(output.jutul_output.states, output.jutul_output.reports)

"""Run `simulation` with every submodel evaluated on the host and assembled on the backend, Control included."""
function solve_assembled_on_device(simulation, backend)
    policy = Dict{Symbol, Jutul.DeviceExecutionMode}(:default => Jutul.AssembleOnDevice)
    simulator = Jutul.transfer_to_backend(simulation.simulator, backend; group_execution = policy)
    input = (
        model_settings = simulation.model.settings, cell_parameters = simulation.cell_parameters,
        cycling_protocol = simulation.cycling_protocol, simulation_settings = simulation.settings,
    )
    config = BattMo.solver_configuration(
        simulator, simulation.model, input, simulation.parameters;
        solver_settings = direct_solver_settings(), info_level = -1,
        rampup_steps = get(simulation.settings, "RampUpSteps", nothing),
        rampup_reference_timestep = get(simulation.settings, "TimeStepDuration", nothing),
    )
    states, reports = Jutul.simulate(simulation.initial_state, simulator, simulation.time_steps; forces = simulation.forces, config)
    return run_summary(states, reports)
end

function check_same_run(result, reference)
    @test result.steps == reference.steps
    @test result.newtons == reference.newtons
    @test length(result.voltage) == length(reference.voltage)
    if length(result.voltage) == length(reference.voltage)
        @test maximum(abs.(result.voltage .- reference.voltage)) < 1.0e-10
    end
    return
end

@testset "Device code path on the KernelAbstractions CPU backend" begin
    cases = [
        ("P2D CC discharge", () -> device_test_simulation()),
        ("P2D CC discharge, TwoPointDiscretization", () -> device_test_simulation(; flow = "TwoPointDiscretization")),
        ("P2D CCCV", () -> device_test_simulation(; protocol = "cccv")),
        ("P2D CC discharge with SEI", () -> device_test_simulation(; sei = true)),
        ("P2D sequence", () -> device_test_simulation(; protocol = sequence_protocol())),
        ("Pouch 6x6 CC discharge", () -> device_test_simulation(; framework = "p4d_pouch", cell = "xu_2015")),
        (
            "Pouch 6x6 CC discharge, TwoPointDiscretization",
            () -> device_test_simulation(; framework = "p4d_pouch", cell = "xu_2015", flow = "TwoPointDiscretization"),
        ),
    ]
    for (label, simulation) in cases
        @testset "$label" begin
            reference = run_summary(solve(simulation(); info_level = -1, solver_settings = direct_solver_settings()))
            device = solve(simulation(); info_level = -1, solver_settings = direct_solver_settings(), execution_backend = CPU())
            check_same_run(run_summary(device), reference)
        end
    end
end

@testset "Control on a device backend: evaluated state read by the hooks" begin
    # All submodels assembled on the backend: the Control state of the simulator storage is then a mirror,
    # refreshed at step boundaries only, while the switching checks need the evaluated state.
    for (label, simulation) in (("P2D CCCV", () -> device_test_simulation(; protocol = "cccv")), ("P2D sequence", () -> device_test_simulation(; protocol = sequence_protocol())))
        @testset "$label" begin
            reference = run_summary(solve(simulation(); info_level = -1, solver_settings = direct_solver_settings()))
            check_same_run(solve_assembled_on_device(simulation(), CPU()), reference)
        end
    end
end

@testset "Dirichlet boundary data grouped by cell" begin
    data = BattMo.dirichlet_boundary_data([1.0, 2.0, 3.0, 4.0], [5, 2, 5, 3])
    @test data.cells == [2, 3, 5]
    @test data.offsets == [1, 2, 3, 5]
    @test data.half_trans == [2.0, 4.0, 1.0, 3.0]
    @test data.faces == [2, 4, 1, 3]
end

# A kernel argument must be isbits once its arrays are converted to device arrays. Adapting to the
# KernelAbstractions CPU backend, and then replacing the arrays by isbits placeholders, checks this without a GPU.
function as_kernel_argument(x, context)
    Adapt = Jutul.KernelExecution.Adapt
    return Adapt.adapt(BattMo.ArrayPlaceholderAdaptor(), Adapt.adapt(context, x))
end

@testset "Models and cross terms are valid kernel arguments" begin
    context = Jutul.KernelAbstractionsContext(CPU())
    for (label, simulation) in (
            ("P2D with SEI", device_test_simulation(; sei = true)),
            ("pouch 6x6", device_test_simulation(; framework = "p4d_pouch", cell = "xu_2015")),
        )
        @testset "$label" begin
            model = simulation.model.multimodel
            for key in Jutul.submodels_symbols(model)
                key == :Control && continue
                @test isbits(as_kernel_argument(Jutul.KernelExecution.cpu_csr_model(model[key]), context))
            end
            for pair in model.cross_terms
                @test isbits(as_kernel_argument(pair.cross_term, context))
            end
        end
    end
end

@testset "Secondary variables compiled as kernels" begin
    # The KernelAbstractions CPU backend compiles kernels with PoCL, under the rules of GPU compilation.
    simulation = device_test_simulation(; sei = true)
    policy = Dict{Symbol, Jutul.DeviceExecutionMode}(:default => Jutul.SolveFullyOnDevice, :Control => Jutul.AssembleOnDevice)
    simulator = Jutul.transfer_to_backend(simulation.simulator, CPU(); group_execution = policy, use_kernels_for_secondary = true)
    input = (
        model_settings = simulation.model.settings, cell_parameters = simulation.cell_parameters,
        cycling_protocol = simulation.cycling_protocol, simulation_settings = simulation.settings,
    )
    config = BattMo.solver_configuration(
        simulator, simulation.model, input, simulation.parameters;
        solver_settings = direct_solver_settings(), info_level = -1,
        rampup_steps = get(simulation.settings, "RampUpSteps", nothing),
        rampup_reference_timestep = get(simulation.settings, "TimeStepDuration", nothing),
    )
    nsteps = 5
    states, reports = Jutul.simulate(simulation.initial_state, simulator, simulation.time_steps[1:nsteps]; forces = simulation.forces, config)
    reference = solve(device_test_simulation(; sei = true); info_level = -1, solver_settings = direct_solver_settings())
    voltage = [only(state[:Control][:ElectricPotential]) for state in states]
    reference_voltage = [only(state[:Control][:ElectricPotential]) for state in reference.jutul_output.states[1:nsteps]]
    @test maximum(abs.(voltage .- reference_voltage)) < 1.0e-10
end

@testset "Unsupported features fail before the transfer" begin
    @test BattMo.kernel_argument_compatible(BattMo.ConstantFunction(1.0))
    expression = BattMo.setup_function("", "2 * c / cmax", "ActiveMaterial", "OpenCircuitPotential")
    @test expression isa BattMo.ExpressionFunction
    @test BattMo.kernel_argument_compatible(expression)
    host_value = Ref(1.0)
    @test !BattMo.kernel_argument_compatible((c, T, refT, cmax) -> c * host_value[])
    # A table read from JSON has arrays of element type Any.
    table = BattMo.setup_function("", Dict("x" => Any[0, 0.5, 1], "y" => Any[1.0, 0.2, 0.1]), "ActiveMaterial", "OpenCircuitPotential")
    @test table isa BattMo.StoichiometryTable
    @test BattMo.kernel_argument_compatible(table)
    @test table(0.25, 298.15, 298.15, 1.0) ≈ 0.6

    model_settings = load_model_settings(; from_default_set = "p2d")
    model_settings["ButlerVolmer"] = "Chayambuka"
    simulation = Simulation(SodiumIonBattery(; model_settings), load_cell_parameters(; from_default_set = "chayambuka_2022"), load_cycling_protocol(; from_default_set = "cc_discharge"))
    @test_throws "ButlerVolmer \"Chayambuka\"" solve(simulation; info_level = -1, execution_backend = CPU())
end

@testset "ParticleSchur solver on the device code path" begin
    # On a device backend the elimination, the preconditioner (backend AMG and ILU(0)) and FGMRES run on the device
    # arrays; the CPU solver with the same AMG rebuild threshold is the reference.
    simulation = () -> device_test_simulation(; framework = "p4d_pouch", cell = "xu_2015")
    reference = run_summary(solve(simulation(); info_level = -1, linear_solver = ParticleSchurSolver(; rebuild_iterations = 50)))
    output = solve(simulation(); info_level = -1, execution_backend = CPU())
    @test output.jutul_output.solver_configuration[:linear_solver] isa ParticleSchurSolver
    result = run_summary(output)
    @test result.steps == reference.steps
    @test abs(result.newtons - reference.newtons) <= 0.02 * reference.newtons
    @test length(result.voltage) == length(reference.voltage)
    if length(result.voltage) == length(reference.voltage)
        @test maximum(abs.(result.voltage .- reference.voltage)) < 1.0e-6
    end
end
