using BattMo, Jutul, Test

# Simulations on an NVIDIA GPU (ExecutionBackend "CUDA"), compared with the CPU. They run where CUDA.jl is installed
# and a GPU is available, and are skipped otherwise (as in continuous integration).

function cuda_test_simulation(; framework = "p4d_pouch", cell = "xu_2015", protocol = "cc_discharge", sei = false, grid = 6)
    cell_parameters = load_cell_parameters(; from_default_set = cell)
    cycling_protocol = load_cycling_protocol(; from_default_set = protocol)
    model_settings = load_model_settings(; from_default_set = framework)
    if sei
        # xu_2015 has no SEI parameters; both negative electrodes are graphite.
        model_settings["SEIModel"] = "Bolay"
        cell_parameters["NegativeElectrode"]["Interphase"] = load_cell_parameters(; from_default_set = "chen_2020")["NegativeElectrode"]["Interphase"]
    end
    if protocol == "cccv"
        # LFP/graphite: charge with a CV phase at 3.6 V, then discharge to 2.5 V, one cycle.
        cycling_protocol["UpperVoltageLimit"] = 3.6
        cycling_protocol["LowerVoltageLimit"] = 2.5
        cycling_protocol["TotalNumberOfCycles"] = 1
        cycling_protocol["InitialStateOfCharge"] = 0.05
    end
    simulation_settings = load_simulation_settings(; from_default_set = framework)
    if framework == "p4d_pouch"
        simulation_settings["ElectrodeWidthGridPoints"] = grid
        simulation_settings["ElectrodeLengthGridPoints"] = grid
    end
    return Simulation(LithiumIonBattery(; model_settings), cell_parameters, cycling_protocol; simulation_settings)
end

function cuda_run_summary(output)
    stats = Jutul.report_stats(output.jutul_output.reports)
    voltage = [only(state[:Control][:ElectricPotential]) for state in output.jutul_output.states]
    return (; voltage, steps = stats.ministeps, newtons = stats.newtons)
end

# An open-circuit potential that interpolates a table in a global constant, as OCP files that tabulate a measured curve do.
# The table is in CPU memory, which a GPU kernel cannot read.
const CUDA_TEST_HOST_OCP_TABLE = Jutul.get_1d_interpolator([0.0, 0.5, 1.0], [1.0, 0.2, 0.1]; cap_endpoints = false)
cuda_test_host_ocp(c, T, refT, cmax) = CUDA_TEST_HOST_OCP_TABLE(c / cmax)

if isnothing(Base.find_package("CUDA"))
    @info "CUDA.jl is not installed: the GPU tests are skipped."
else
    using CUDA
    if !CUDA.functional()
        @info "No functional GPU: the GPU tests are skipped."
    else
        CUDA.allowscalar(false)
        @testset "Simulations on CUDA" begin
            cases = (
                ("pouch, ParticleSchur", () -> cuda_test_simulation(), ParticleSchurSolver(; rebuild_iterations = 50), nothing),
                ("pouch with SEI, CCCV", () -> cuda_test_simulation(; protocol = "cccv", sei = true), ParticleSchurSolver(; rebuild_iterations = 50), nothing),
                ("P2D, Direct", () -> cuda_test_simulation(; framework = "p2d", cell = "chen_2020"), nothing, load_solver_settings(; from_default_set = "direct")),
            )
            for (label, simulation, cpu_solver, solver_settings) in cases
                @testset "$label" begin
                    settings = isnothing(solver_settings) ? (;) : (; solver_settings)
                    cpu_kwargs = isnothing(cpu_solver) ? settings : merge(settings, (; linear_solver = cpu_solver))
                    reference = cuda_run_summary(solve(simulation(); info_level = -1, cpu_kwargs...))
                    result = cuda_run_summary(solve(simulation(); info_level = -1, execution_backend = "CUDA", settings...))
                    @test result.steps == reference.steps
                    @test abs(result.newtons - reference.newtons) <= 0.02 * reference.newtons
                    @test length(result.voltage) == length(reference.voltage)
                    if length(result.voltage) == length(reference.voltage)
                        @test maximum(abs.(result.voltage .- reference.voltage)) < 1.0e-6
                    end
                end
            end
        end
        @testset "A parameter function of host data names the parameter" begin
            cell_parameters = load_cell_parameters(; from_default_set = "chen_2020")
            cell_parameters["NegativeElectrode"]["ActiveMaterial"]["OpenCircuitPotential"] = Dict("FunctionName" => "cuda_test_host_ocp")
            simulation = Simulation(LithiumIonBattery(), cell_parameters, load_cycling_protocol(; from_default_set = "cc_discharge"))
            @test_throws "cannot run on the device: ocp_func of NegativeElectrodeActiveMaterial (cuda_test_host_ocp)" solve(
                simulation; info_level = -1, execution_backend = "CUDA", solver_settings = load_solver_settings(; from_default_set = "direct"),
            )
        end
    end
end
