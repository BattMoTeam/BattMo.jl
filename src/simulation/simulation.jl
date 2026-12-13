export Simulation
export solve
export setup_config

struct ControlRampTimestepSelector <: Jutul.AbstractTimestepSelector
    timestep::Float64
end

Jutul.pick_first_timestep(::ControlRampTimestepSelector, sim, config, dT, forces) = Inf
Jutul.pick_cut_timestep(::ControlRampTimestepSelector, sim, config, dt, dT, forces, reports, cut_count) = dt
Jutul.valid_timestep(::ControlRampTimestepSelector, dt) = dt

"""Controller of the battery simulated by `sim`, as evaluated (see `control_states`)."""
function simulator_controller(sim)
    state, _ = control_states(get_simulator_storage(sim), get_simulator_model(sim))
    return state.Controller
end

function Jutul.pick_next_timestep(sel::ControlRampTimestepSelector, sim, config, dt_prev, dT, forces, reports, current_reports, step_index, new_step)
    controller = simulator_controller(sim)
    if hasfield(typeof(controller), :ramp_active) && controller.ramp_active
        remaining = controller.ramp_start_time + controller.ramp_duration - controller.time
        if remaining > 0
            return min(sel.timestep, remaining)
        end
    end
    return dT
end

"""
    SequenceStepTimestepSelector(policy)

Time steps for a `SequencePolicy`. While the active step ends after a set time (a rest step, or a step with a
duration), the time left is divided into equal steps no longer than the maximum time step of the simulator and twice
the previous step, so that the last one ends the step on time instead of overshooting it.
"""
mutable struct SequenceStepTimestepSelector{P} <: Jutul.AbstractTimestepSelector
    policy::P
    # The last time step picked. Jutul limits how fast a time step may shrink, which would overshoot a step that a cut
    # at a report time has left short, so valid_timestep, applied after that limit, enforces it.
    timestep::Float64
end

SequenceStepTimestepSelector(policy) = SequenceStepTimestepSelector(policy, Inf)

function Jutul.pick_first_timestep(sel::SequenceStepTimestepSelector, sim, config, dT, forces)
    return sel.timestep = sequence_step_timestep(sel, sim, config[:max_timestep])
end

Jutul.pick_cut_timestep(::SequenceStepTimestepSelector, sim, config, dt, dT, forces, reports, cut_count) = dt
Jutul.valid_timestep(sel::SequenceStepTimestepSelector, dt) = min(dt, sel.timestep)

function Jutul.pick_next_timestep(sel::SequenceStepTimestepSelector, sim, config, dt_prev, dT, forces, reports, current_reports, step_index, new_step)
    return sel.timestep = sequence_step_timestep(sel, sim, min(config[:max_timestep], 2 * dt_prev))
end

function sequence_step_timestep(sel::SequenceStepTimestepSelector, sim, longest)
    controller = simulator_controller(sim)
    sequence_complete(sel.policy, controller) && return Inf
    remaining = remaining_step_time(sel.policy.steps[controller.step_index], controller)
    if isnothing(remaining) || remaining <= SEQUENCE_STEP_TIME_TOLERANCE
        return Inf
    end
    return remaining / ceil(remaining / longest)
end

"""
    SequenceComplete(policy)

Ends the simulation in the time step that ends the last step of a `SequencePolicy`. Jutul checks it after the
controller update of each converged time step, which is where the sequence advances past its last step, so that the
state that ends the sequence is the last one output.
"""
struct SequenceComplete{P} <: Jutul.AbstractTerminationCriterion
    policy::P
end

function Jutul.timestepping_is_done(c::SequenceComplete, sim, states, substates, reports, recorder)
    return sequence_complete(c.policy, simulator_controller(sim))
end

function control_rampup_time(policy)
    if policy isa Union{CyclingCVPolicy, SequencePolicy}
        return policy.rampup_time
    else
        return 0.0
    end
end


"""
		abstract type AbstractSimulation

Abstract type for Simulation structs. Subtypes of `AbstractSimulation` represent specific simulation configurations.
"""
abstract type AbstractSimulation end


"""
	Simulation(model::ModelConfigured,
				   cell_parameters::CellParameters,
				   cycling_protocol::CyclingProtocol;
				   simulation_settings::SimulationSettings = get_default_simulation_settings(model))

Constructs a `Simulation` object that sets up and validates all necessary components for simulating a battery model.

# Arguments
- `model::ModelConfigured`: A fully configured model object that includes the physical and numerical setup.
- `cell_parameters::CellParameters`: Parameters defining the physical characteristics of the battery cell.
- `cycling_protocol::CyclingProtocol`: The protocol specifying the charging/discharging cycles for the simulation.
- `simulation_settings::SimulationSettings` (optional): Configuration settings controlling solver behavior, time stepping, etc. If not provided, default settings are generated based on the model.
- `time_steps` (optional): A pre-computed array of time steps to use for the simulation. If `nothing` (default), time steps are computed from the cycling protocol and simulation settings.
- `state0` (optional): A pre-computed initial state to use for the simulation. If `nothing` (default), the initial state is computed from the model and cycling protocol.
- `output_all_secondary_variables::Bool` (optional): If `true`, include all secondary variables (e.g. `SolidDiffFlux`, `DmuDc`, `ChemCoef`) in output states. Default is `false`; missing secondary fields are initialized when an output state is reused as `initial_state` in a subsequent simulation.

# Behavior
- Validates `model`, `cell_parameters`, `cycling_protocol`, and `simulation_settings`.
- Sets up default solver options if not explicitly defined.
- Initializes computational grids and couplings.
- Configures the physical model and parameters.
- Prepares the initial simulation state and external forcing functions.
- Instantiates a `Simulator` from the Jutul framework with the prepared state and parameters.
- Defines the time-stepping strategy for the simulation.
- Assembles a simulation configuration object used to control execution.

# Returns
A `Simulation` struct instance that includes:
- Validation flag (`is_valid`)
- Prepared simulation components: model, grids, couplings, parameters, initial state, forces, time steps, and simulator instance.

# Throws
- An error if `model.is_valid == false`, halting construction with a helpful message.

"""
struct Simulation <: AbstractSimulation
    model::ModelConfigured
    cell_parameters::CellParameters
    cycling_protocol::CyclingProtocol
    settings::SimulationSettings
    time_steps::Any
    forces::Any
    initial_state::Any
    grids::Any
    couplings::Any
    parameters::Any
    simulator::Any
    output_all_secondary_variables::Bool
    is_valid::Bool
    validate::Bool
    global_maps::Any
    decoupled_thermal::Any

    function Simulation(
            model::M,
            cell_parameters::CellParameters,
            cycling_protocol::CyclingProtocol;
            simulation_settings::SimulationSettings = get_default_simulation_settings(model),
            time_steps = nothing,
            initial_state = nothing,
            output_all_secondary_variables::Bool = false,
            hook = nothing,
            validate::Bool = true,
            kwargs...,
        ) where {M <: ModelConfigured}

        model_settings = model.settings

        if validate
            model_is_valid = model.is_valid

            if !model_is_valid
                error(
                    """
                    Oops! Your Model object is not valid. 🛑

                    TIP: Validation happens when instantiating the Model object.
                    Check the warnings to see exactly where things went wrong. 🔍

                    """,
                )
            end

            cell_parameters_is_valid = validate_parameter_set(cell_parameters, model_settings)
            cycling_protocol_is_valid = validate_parameter_set(cycling_protocol, model_settings)
            simulation_settings_is_valid = validate_parameter_set(simulation_settings, model_settings)

            is_valid = model_is_valid &&
                cell_parameters_is_valid &&
                cycling_protocol_is_valid &&
                simulation_settings_is_valid
        else
            is_valid = true
        end

        input = (
            model_settings = model_settings,
            cell_parameters = cell_parameters,
            cycling_protocol = cycling_protocol,
            simulation_settings = simulation_settings,
            time_steps = time_steps,
            initial_state = initial_state,
            output_all_secondary_variables = output_all_secondary_variables,
        )

        if validate
            try
                sim_cfg = Logging.with_logger(Logging.NullLogger()) do
                    simulation_configuration(model, input)
                end
            catch e
                if !is_valid
                    error(
                        """
                        Oops! Your Simulation object cannot be configured because some of your input is not valid. 🛑

                        Check the warnings to see where things went wrong. 🔍

                        """,
                    )
                else
                    rethrow(e)
                end
            end
        else
            sim_cfg = simulation_configuration(model, input)
        end

        if haskey(model.settings, "ThermalModel") && model.settings["ThermalModel"] == "Decoupled"
            thermal_simulation = sim_cfg.thermal_simulation

        else
            thermal_simulation = nothing
        end


        return new(
            sim_cfg.model,
            cell_parameters,
            cycling_protocol,
            simulation_settings,
            sim_cfg.time_steps,
            sim_cfg.forces,
            sim_cfg.initial_state,
            sim_cfg.grids,
            sim_cfg.couplings,
            sim_cfg.parameters,
            sim_cfg.simulator,
            output_all_secondary_variables,
            is_valid,
            validate,
            sim_cfg.global_maps,
            thermal_simulation,
        )
    end
end


function simulation_configuration(model, input)

    if haskey(model.settings, "ThermalModel")
        model.settings["TemperatureDependence"] = "Arrhenius"
    end

    # Setup grids and couplings
    grids, couplings, global_maps = setup_grids_and_couplings(model, input)

    # Setup simulation
    model, parameters = setup_model!(model, input, grids, couplings; global_maps)

    # The parameter functions are called directly. A function loaded from a file above is newer than this
    # call, so the configuration continues in the latest world.
    return Base.invokelatest(finish_simulation_configuration, model, input, grids, couplings, global_maps, parameters)

end

function finish_simulation_configuration(model, input, grids, couplings, global_maps, parameters)

    # Setup initial state
    initial_state = setup_initial_state(input, model)

    # Setup forces
    forces = setup_forces(model.multimodel)

    # Add all secondary variables to output if requested
    if get(input, :output_all_secondary_variables, false)
        for key in submodels_symbols(model.multimodel)
            submodel = model.multimodel[key]
            union!(submodel.output_variables, keys(submodel.secondary_variables))
        end
    end

    # Setup jutul simulator
    simulator = Simulator(model.multimodel; state0 = initial_state, parameters = parameters, copy_state = true)

    # Setup time steps
    time_steps = setup_timesteps(input)

    if haskey(model.settings, "ThermalModel") && model.settings["ThermalModel"] == "Decoupled"

        submodels = model.multimodel.models

        thermal_model, thermal_parameters = setup_thermal_model(model, submodels, input, grids, global_maps)
        # thermal_model, thermal_parameters = setup_thermal_model(input, grids)

        return (
            model = model,
            grids = grids,
            couplings = couplings,
            parameters = parameters,
            initial_state = initial_state,
            forces = forces,
            simulator = simulator,
            time_steps = time_steps,
            global_maps = global_maps,
            thermal_simulation = (
                model = thermal_model,
                parameters = thermal_parameters,
            ),
        )


    else

        return (
            model = model,
            grids = grids,
            couplings = couplings,
            parameters = parameters,
            initial_state = initial_state,
            forces = forces,
            simulator = simulator,
            time_steps = time_steps,
            global_maps = global_maps,
        )
    end

end

function solve_decoupled_thermal_model(model, cycling_protocol, thermal_parameters, parameters, thermal_model, jutul_states, maps, timesteps)

    thermal_forces = []
    sources = []
    for (i, state) in enumerate(jutul_states)
        state = BattMo.get_state_with_secondary_variables(model.multimodel, state, parameters)
        src, stepsources = BattMo.get_energy_source_by_type!(thermal_model, model, state, maps)
        push!(thermal_forces, (value = src,))
        push!(sources, stepsources)
    end

    nc = number_of_cells(thermal_model.domain)
    T0 = cycling_protocol["InitialTemperature"] * ones(nc)

    thermal_state0 = setup_state(thermal_model, Dict(:Temperature => T0))

    thermal_sim = Simulator(
        thermal_model;
        state0 = thermal_state0,
        parameters = thermal_parameters,
        copy_state = true,
    )

    decoupled_thermal_states = simulate(thermal_sim, timesteps[1:length(jutul_states)]; info_level = -1, forces = thermal_forces)

    return decoupled_thermal_states

end


#########
# Solve #
#########

"""
	solve(problem::Simulation;
			  accept_invalid = false,
			  hook = nothing,
			  info_level = 0,
			  end_report = info_level > -1,
			  include_initial_state = false,
			  expand_substates = false,
			  kwargs...)

Solves a battery `Simulation` problem by executing the simulation workflow defined in `solve_simulation`.

# Arguments
- `problem::Simulation`: A fully constructed `Simulation` object, containing all model parameters, solver settings, and initial conditions.
- `accept_invalid::Bool` (optional): If `true`, bypasses the internal validation check on the `Simulation` object. Use with caution. Default is `false`.
- `hook` (optional): A user-defined callback or observer function that can be inserted into the simulation loop.
- `info_level::Int` (optional): Controls verbosity of simulation logging and output. Default is `0`.
- `end_report::Bool` (optional): Whether to print a summary report after simulation. Defaults to `true` if `info_level > -1`.
- `include_initial_state::Bool` (optional): If `true`, the initial state (at `t = 0`) is
  prepended to the output time series (`Time`, `Voltage`, `Current`, capacity, etc.).
  This eliminates the gap between the initial condition and the first solver output,
  improving plots and RMSE comparisons when restarting from a saved state.  Default is `false`.
- `expand_substates::Bool` (optional): If `true`, the returned BattMo output is sampled at
  every accepted solver substate instead of only at report timesteps. The output format is
  unchanged; time-dependent arrays simply contain more time points, and
  `jutul_output.report_indices` locates the report timesteps among them. Overrides the
  `ExpandSubstates` solver setting, which defaults to `false`.
- `kwargs...`: Additional keyword arguments forwarded to `solve_simulation`.

# Behavior
- Validates the `Simulation` object unless `accept_invalid` is `true`.
- Prepares simulation configuration options, including verbosity and report behavior.
- Calls `solve_simulation`, passing in the simulation problem and configuration.

# Returns
- The result of `solve_simulation`, typically containing simulation outputs such as state trajectories, solver diagnostics, and performance metrics.

# Throws
- An error if the `Simulation` object is invalid and `accept_invalid` is not set to `true`.

# Example
```julia
sim = Simulation(model, cell_parameters, cycling_protocol)
result = solve(sim; info_level = 1)

# Include initial state in the time series output
result = solve(sim; include_initial_state = true)
```
"""
function solve(
        problem::Simulation;
        accept_invalid::Bool = false,
        solver_settings = get_default_solver_settings(problem.model),
        logger = nothing,
        include_initial_state = false,
        kwargs...,
    )

    validate = problem.validate

    if accept_invalid && !validate
        error("If accept_invalid = true, validation must be enabled")
    end

    if validate && !problem.is_valid && !accept_invalid
        error(
            """
            Your Simulation object is not valid.

            TIP: Validation happens when instantiating the Simulation object.
            Check the warnings to see exactly where things went wrong.

            If you are confident you know what you are doing, you can bypass this
            validation result when solving:

            	solve(sim; accept_invalid = true)

            Note that `accept_invalid = true` only applies when validation is enabled.
            """,
        )
    end

    # The parameter functions are called directly: run in the latest world, in case some were defined
    # after the caller of solve was compiled (functions loaded from files when the Simulation was built).
    return Base.invokelatest(
        solve_simulation,
        problem;
        solver_settings,
        logger,
        include_initial_state,
        validate,
        accept_invalid,
        kwargs...,
    )

end

"""
	solve_simulation(sim::Simulation;
							  hook = nothing,
							  kwargs...)

Executes the simulation workflow for a battery `Simulation` object by advancing the system state over the defined time steps using the configured solver and model.

# Arguments
- `sim::Simulation`: A `Simulation` instance containing all preconfigured simulation components including model, state, solver, time steps, and settings.
- `hook` (optional): A user-supplied callback function to be invoked *before* the simulation begins. Useful for modifying or logging internal simulation structures (e.g., for debugging, monitoring, or visualization).
- `kwargs...`: Additional keyword arguments passed to the lower-level solver configuration.

# Behavior
- Extracts all relevant simulation components from the `Simulation` object.
- Optionally invokes a user-defined `hook` function with simulation internals.
- Calls the `simulate` function to perform time integration across defined time steps.
- Constructs a set of metadata dictionaries for downstream analysis or inspection.

# Returns
A named tuple with the following fields:
- `states`: The computed simulation states over all time steps.
- `cellSpecifications`: Cell-level metrics computed from the final model state.
- `reports`: Simulation logs and diagnostics generated during execution.
- `input`: A dictionary of the original input settings used in the simulation.
- `extra`: A dictionary containing internal simulation structures such as:
  - Simulator, initial state, parameters
  - Grids and couplings
  - Time steps and configuration
  - Model, cell parameters, cycling protocol

# Example
```julia
result = solve_simulation(sim)
```
"""
function solve_simulation(
        sim::Union{Simulation, NamedTuple};
        solver_settings,
        logger = nothing,
        include_initial_state = false,
        expand_substates = nothing,
        validate::Bool = true,
        accept_invalid::Bool = false,
        execution_backend = nothing,
        kwargs...,
    )

    simulator = sim.simulator
    model = sim.model
    state0 = sim.initial_state
    forces = sim.forces
    timesteps = sim.time_steps
    grids = sim.grids
    couplings = sim.couplings
    parameters = sim.parameters
    simulation_settings = sim.settings
    cell_parameters = sim.cell_parameters
    cycling_protocol = sim.cycling_protocol
    global_maps = sim.global_maps

    # The keyword overrides the solver setting. A device run transfers the simulator built from the host model.
    backend = resolve_execution_backend(something(execution_backend, get(solver_settings, "ExecutionBackend", "CPU")))
    if !isnothing(backend)
        check_device_support(model)
        simulator = device_simulator(simulator, backend)
    end

    # Setup solver configuration
    cfg = solver_configuration(
        simulator,
        model,
        (
            model_settings = model.settings,
            cell_parameters = cell_parameters,
            cycling_protocol = cycling_protocol,
            simulation_settings = simulation_settings,
        ),
        parameters;
        solver_settings,
        rampup_steps = get(simulation_settings, "RampUpSteps", nothing),
        rampup_reference_timestep = get(simulation_settings, "TimeStepDuration", nothing),
        validate,
        accept_invalid,
        logger,
        expand_substates,
        kwargs...,
    )

    # Jutul stores substates exactly when ExpandSubstates asks for them. Read the flag before
    # simulating, since keywords passed on to Jutul may change the configuration.
    expand_substates = cfg[:output_substates]


    # Setup hook if given
    hook = get(kwargs, :hook, nothing)
    if !isnothing(hook)
        hook(
            simulator,
            model.multimodel,
            state0,
            forces,
            timesteps,
            cfg,
        )
    end


    local tmp_states, jutul_reports
    try
        tmp_states, jutul_reports = simulate(state0, simulator, timesteps; forces = forces, config = cfg, kwargs...)
    catch err
        isnothing(backend) && rethrow()
        device_error = device_compile_error(err, model)
        device_error === err && rethrow()
        throw(device_error)
    end

    output_states = tmp_states
    report_indices = collect(eachindex(tmp_states))
    if expand_substates
        expanded = expand_report_states(tmp_states)
        output_states = expanded.states
        report_indices = expanded.report_indices
        # The expanded list replaces the nesting.
        for state in output_states
            pop!(state, :substates, nothing)
        end
    end


    # perfom decoupled thermal simulation if needed

    if haskey(model.settings, "ThermalModel") && model.settings["ThermalModel"] == "Decoupled"
        thermal_sim = sim.decoupled_thermal

        thermal_parameters = thermal_sim.parameters
        thermal_model = thermal_sim.model

        thermal_timesteps = if expand_substates
            diff(vcat(0.0, [state[:Control][:Controller].time for state in output_states]))
        else
            timesteps
        end
        decoupled_thermal_states = solve_decoupled_thermal_model(model, cycling_protocol, thermal_parameters, parameters, thermal_model, output_states, global_maps, thermal_timesteps)


        # Add decoupled thermal states to the output states
        for i in eachindex(output_states)
            output_states[i][:ThermalModel] = decoupled_thermal_states[i][:state]
            if !expand_substates
                jutul_reports[i][:ThermalModel] = decoupled_thermal_states[i][:report]
            end
        end


    end


    jutul_output = (
        states = output_states,
        reports = jutul_reports,
        solver_configuration = cfg,
        multimodel = model.multimodel,
        report_indices = report_indices,
    )


    input = FullSimulationInput(
        Dict(
            "BaseModel" => string(nameof(typeof(model))),
            "ModelSettings" => model.settings.all,
            "CellParameters" => cell_parameters.all,
            "CyclingProtocol" => cycling_protocol.all,
            "SimulationSettings" => simulation_settings.all,
            "SolverSettings" => solver_settings.all,
        ),
    )

    # Optionally include the initial state as the first data point
    if include_initial_state
        jutul_output_for_ts = (
            states = vcat([deepcopy(state0)], output_states),
            reports = jutul_reports,
            solver_configuration = cfg,
            multimodel = model.multimodel,
        )
    else
        jutul_output_for_ts = jutul_output
    end

    time_series = get_output_time_series(jutul_output_for_ts)
    states = get_output_states(jutul_output, grids, input)
    metrics = get_output_metrics(jutul_output)

    return SimulationOutput(
        time_series,
        states,
        metrics,
        input,
        jutul_output,
        model,
        sim,
    )

end


function overwrite_solver_settings_kwargs!(solver_settings; kwargs...)
    settings = kwarg_dict(; kwargs...)  # Convert kwargs to Dict

    # Initialize return variables as nothing
    linear_solver = nothing
    relaxation = nothing
    timestep_selectors = nothing

    for (dict_key, dict) in settings
        if !isnothing(dict) && !ismissing(dict)
            if dict_key == "LinearSolver"
                if isa(dict, Dict)
                    solver_settings[dict_key] = dict
                else
                    solver_settings[dict_key] = Dict("Method" => "UserDefined")
                    linear_solver = dict
                end

            else

                for (key, value) in dict

                    if !isnothing(value) && !ismissing(value)

                        if key == "TimeStepSelectors"
                            if isa(value, String)
                                solver_settings[dict_key][key] = value
                            else
                                solver_settings[dict_key][key] = "UserDefined"
                                timestep_selectors = value
                            end

                        elseif key == "Relaxation"
                            if isa(value, String)
                                solver_settings[dict_key][key] = value
                            else
                                solver_settings[dict_key][key] = "UserDefined"
                                relaxation = value
                            end


                        else
                            # Overwrite for all other keys
                            solver_settings[dict_key][key] = value

                        end
                    end
                end

            end
        end

    end

    return (
        solver_settings = solver_settings,
        linear_solver = linear_solver,
        relaxation = relaxation,
        timestep_selectors = timestep_selectors,
    )

end


function kwarg_dict(; kwargs...)
    kwarg_dict = Dict(
        "NonLinearSolver" => Dict(
            "MaxTimestepCuts" => get(kwargs, :max_timestep_cuts, nothing),
            "MaxTimestep" => get(kwargs, :max_timestep, nothing),
            "MinTimestep" => get(kwargs, :min_timestep, nothing),
            "TimestepMaxIncrease" => get(kwargs, :timestep_max_increase, nothing),
            "TimestepMaxDecrease" => get(kwargs, :timestep_max_decrease, nothing),
            "MaxResidual" => get(kwargs, :max_residual, nothing),
            "MaxNonLinearIterations" => get(kwargs, :max_nonlinear_iterations, nothing),
            "MinNonLinearIterations" => get(kwargs, :min_nonlinear_iterations, nothing),
            "FailureCutsTimesteps" => get(kwargs, :failure_cuts_timestep, nothing),
            "CheckBeforeSolve" => get(kwargs, :check_before_solve, nothing),
            "AlwaysUpdateSecondary" => get(kwargs, :always_update_secondary, nothing),
            "ErrorOnIncomplete" => get(kwargs, :error_on_incomplete, nothing),
            "CuttingCriterion" => get(kwargs, :cutting_criterion, nothing),
            "Tolerances" => get(kwargs, :tolerances, nothing),
            "TolFactorFinalIteration" => get(kwargs, :tol_factor_final_iteration, nothing),
            "SafeMode" => get(kwargs, :safe_mode, nothing),
            "ExtraTiming" => get(kwargs, :extra_timing, nothing),
            "TimeStepSelectors" => get(kwargs, :timestep_selectors, nothing),
            "Relaxation" => get(kwargs, :relaxation, nothing),
        ),
        "LinearSolver" => get(kwargs, :linear_solver, nothing),
        "Verbose" => Dict(
            "InfoLevel" => get(kwargs, :info_level, nothing),
            "DebugLevel" => get(kwargs, :debug_level, nothing),
            "EndReport" => get(kwargs, :end_report, nothing),
            "ASCIITerminal" => get(kwargs, :ascii_terminal, nothing),
            "ID" => get(kwargs, :id, nothing),
            "ProgressColor" => get(kwargs, :progress_color, nothing),
            "ProgressGlyphs" => get(kwargs, :progress_glyphs, nothing),
        ),
        "Output" => Dict(
            "OutputPath" => get(kwargs, :output_path, nothing),
            "OutputStates" => get(kwargs, :output_states, nothing),
            "OutputReports" => get(kwargs, :output_reports, nothing),
            "InMemoryReports" => get(kwargs, :in_memory_reports, nothing),
            "ReportLevel" => get(kwargs, :report_level, nothing),
            "ExpandSubstates" => get(kwargs, :expand_substates, nothing),
        ),
    )

    return kwarg_dict
end

function process_solver_settings_kwargs(solver_settings; kwargs...)


    # Validate solver settings
    solver_settings_is_valid = validate_parameter_set(solver_settings)
    return solver_settings_is_valid
end

######################################
# Setup solver configuration options #
######################################

"""
		setup_configuration(sim::JutulSimulator,
							model::MultiModel,
							parameters;
							inputparams::AdvancedDictInput,
							extra_timing::Bool,
							use_model_scaling,
							kwargs...)

Sets up the config object used during simulation. In this current version this
setup is the same for json and mat files. The specific setup values should
probably be given as inputs in future versions of BattMo.jl
"""
function solver_configuration(
        sim::JutulSimulator,
        model::Battery,
        input,
        parameters;
        use_model_scaling::Bool = true,
        solver_settings,
        rampup_steps = nothing,
        rampup_reference_timestep = nothing,
        logger = nothing,
        validate::Bool = true,
        accept_invalid::Bool = false,
        kwargs...,
    )

    multimodel = model.multimodel
    solver_settings = deepcopy(solver_settings)

    overwritten_settings = overwrite_solver_settings_kwargs!(solver_settings; kwargs...)
    solver_settings = overwritten_settings.solver_settings

    if validate
        solver_settings_is_valid = validate_parameter_set(solver_settings)

        if !solver_settings_is_valid && !accept_invalid
            error(
                """
                Your SolverSettings are not valid.

                TIP: Solver settings are validated when calling `solve`.
                Check the warnings to see exactly where things went wrong.

                If you are confident you know what you are doing, you can bypass this
                validation result when solving:

                	solve(sim; accept_invalid = true)

                Note that `accept_invalid = true` only applies when validation is enabled.
                """,
            )
        end
    end

    non_linear_solver = solver_settings["NonLinearSolver"]
    linear_solver_dict = solver_settings["LinearSolver"]
    output = solver_settings["Output"]
    verbose = solver_settings["Verbose"]
    expand_substates_setting = get(output, "ExpandSubstates", false)

    relaxation = non_linear_solver["Relaxation"]
    if relaxation == "NoRelaxation"
        relax = NoRelaxation()
    elseif relaxation == "SimpleRelaxation"
        relax = SimpleRelaxation()
    elseif relaxation == "UserDefined"
        relax = overwritten_settings.relaxation
    else
        error("Relaxation method $(relaxation) not recognized. Only 'NoRelaxation' and 'SimpleRelaxation' are currently implemented.")
    end

    timestep_selector = non_linear_solver["TimeStepSelectors"]
    if timestep_selector == "TimestepSelector"
        timesel = Jutul.AbstractTimestepSelector[TimestepSelector()]
    elseif timestep_selector == "UserDefined"
        # Copy, since a ramp-up selector may be added below.
        timesel = Jutul.AbstractTimestepSelector[overwritten_settings.timestep_selectors...]
    else
        error("Timestep selector $(timestep_selector) not recognized. Only 'TimestepSelector' is currently implemented.")
    end

    control_ramp_time = control_rampup_time(multimodel[:Control].system.policy)
    if !isnothing(rampup_steps) && rampup_steps > 0 && control_ramp_time > 0
        ramp_dt = Float64(control_ramp_time) / rampup_steps
        push!(timesel, ControlRampTimestepSelector(ramp_dt))
    end
    if multimodel[:Control].system.policy isa SequencePolicy
        push!(timesel, SequenceStepTimestepSelector(multimodel[:Control].system.policy))
    end

    on_device = on_device_backend(get_simulator_model(sim))
    if linear_solver_dict["Method"] == "UserDefined"
        linear_solver = overwritten_settings.linear_solver
    else
        linear_solver = battery_linsolve(multimodel, linear_solver_dict; on_device)
    end
    # The model of a device simulator holds device data: the Schur solver takes its equation scalings from the host model.
    if on_device && linear_solver isa ParticleSchurSolver && isnothing(linear_solver.scalings)
        linear_solver.scalings = get_scalings(multimodel, parameters)
    end

    cfg = simulator_config(
        sim;
        info_level = verbose["InfoLevel"],
        debug_level = verbose["DebugLevel"],
        end_report = verbose["EndReport"],
        ascii_terminal = verbose["ASCIITerminal"],
        id = verbose["ID"],
        progress_color = Symbol(verbose["ProgressColor"]),
        progress_glyphs = Symbol(verbose["ProgressGlyphs"]),
        max_timestep_cuts = non_linear_solver["MaxTimestepCuts"],
        max_timestep = non_linear_solver["MaxTimestep"],
        min_timestep = get(non_linear_solver, "MinTimestep", 0.0),
        timestep_max_increase = non_linear_solver["TimestepMaxIncrease"],
        timestep_max_decrease = non_linear_solver["TimestepMaxDecrease"],
        max_residual = non_linear_solver["MaxResidual"],
        max_nonlinear_iterations = non_linear_solver["MaxNonLinearIterations"],
        min_nonlinear_iterations = non_linear_solver["MinNonLinearIterations"],
        failure_cuts_timestep = non_linear_solver["FailureCutsTimesteps"],
        check_before_solve = non_linear_solver["CheckBeforeSolve"],
        always_update_secondary = non_linear_solver["AlwaysUpdateSecondary"],
        error_on_incomplete = non_linear_solver["ErrorOnIncomplete"],
        cutting_criterion = non_linear_solver["CuttingCriterion"],
        tol_factor_final_iteration = non_linear_solver["TolFactorFinalIteration"],
        safe_mode = non_linear_solver["SafeMode"],
        extra_timing = non_linear_solver["ExtraTiming"],
        linear_solver = linear_solver,
        relaxation = relax,
        timestep_selectors = timesel,
        output_states = output["OutputStates"],
        output_reports = output["OutputReports"],
        output_path = output["OutputPath"] == "" ? nothing : output["OutputPath"],
        in_memory_reports = output["InMemoryReports"],
        report_level = output["ReportLevel"],
        # Jutul stores the substates that ExpandSubstates expands into the output.
        output_substates = expand_substates_setting,
    )

    if !isnothing(rampup_reference_timestep) && !isnothing(rampup_steps) && rampup_steps > 0 && control_ramp_time > 0
        ramp_dt = Float64(control_ramp_time) / rampup_steps
        ramp_decrease = ramp_dt / Float64(rampup_reference_timestep)
        cfg[:timestep_max_decrease] = min(cfg[:timestep_max_decrease], ramp_decrease)
    end

    if !isnothing(logger)
        cfg[:post_iteration_hook] = logger
    end

    if use_model_scaling
        scalings = get_scalings(multimodel, parameters)
        tol_default = 1.0e-5
        for scaling in scalings
            model_label = scaling[:model_label]
            equation_label = scaling[:equation_label]
            value = scaling[:value]
            cfg[:tolerances][model_label][equation_label] = value * tol_default
        end
    else
        for key in submodels_symbols(multimodel)
            cfg[:tolerances][key][:default] = 1.0e-5
        end
    end

    # Explicit tolerances must override model defaults, including small SEI flux tolerances.
    for (name, tolerances) in non_linear_solver["Tolerances"]
        model_name = Symbol(name)
        if tolerances isa AbstractDict
            model_tolerances = get!(cfg[:tolerances], model_name, Dict{Symbol, Any}())
            for (equation, tolerance) in tolerances
                model_tolerances[Symbol(equation)] = tolerance
            end
        else
            cfg[:tolerances][model_name] = tolerances
        end
    end

    if multimodel[:Control].system.policy isa CyclingCVPolicy || multimodel[:Control].system.policy isa CCPolicy || multimodel[:Control].system.policy isa RestPolicy || multimodel[:Control].system.policy isa SequencePolicy
        if multimodel[:Control].system.policy isa CyclingCVPolicy
            cfg[:tolerances][:global_convergence_check_function] = (model, storage) -> check_constraints(model, storage)
        elseif multimodel[:Control].system.policy isa CCPolicy && multimodel[:Control].system.policy.numberOfCycles > 0
            cfg[:tolerances][:global_convergence_check_function] = (model, storage) -> check_constraints(model, storage)
        elseif multimodel[:Control].system.policy isa SequencePolicy
            cfg[:tolerances][:global_convergence_check_function] = (model, storage) -> check_constraints(model, storage)
            cfg[:termination_criterion] = SequenceComplete(multimodel[:Control].system.policy)
        end

        function post_hook(done, report, sim, dt, forces, max_iter, cfg)

            m = get_simulator_model(sim)
            control_state, _ = control_states(get_simulator_storage(sim), m)

            if multimodel[:Control].system.policy isa CyclingCVPolicy

                if control_state.Controller.numberOfCycles >= m[:Control].system.policy.numberOfCycles
                    report[:stopnow] = true
                else
                    report[:stopnow] = false
                end

            elseif multimodel[:Control].system.policy isa CCPolicy

                if multimodel[:Control].system.policy.numberOfCycles == 0

                    if multimodel[:Control].system.policy.initialControl == "charging"

                        if control_state.ElectricPotential[1] >= multimodel[:Control].system.policy.upperCutoffVoltage
                            report[:stopnow] = true
                        else
                            report[:stopnow] = false
                        end

                    elseif multimodel[:Control].system.policy.initialControl == "discharging"

                        if control_state.ElectricPotential[1] <= multimodel[:Control].system.policy.lowerCutoffVoltage
                            report[:stopnow] = true

                        else

                            report[:stopnow] = false
                        end
                    end
                else
                    if control_state.Controller.numberOfCycles >= multimodel[:Control].system.policy.numberOfCycles
                        report[:stopnow] = true
                    else
                        report[:stopnow] = false
                    end
                end
            elseif multimodel[:Control].system.policy isa RestPolicy
                report[:stopnow] = control_state.Controller.time >= m[:Control].system.policy.duration
            end

            return (done, report)

        end

        # Perform thermal simulation
        if haskey(input.model_settings, "ThermalModel") && input.model_settings["ThermalModel"] == "Sequential"

            post_hook = BattMo.setup_thermal_post_ministep_hook(model, input, post_hook; Temperature = input.cycling_protocol["InitialTemperature"])

        end

        cfg[:post_ministep_hook] = post_hook

    end

    return cfg

end


function get_scalings(model, parameters)

    eldes = (:NegativeElectrodeActiveMaterial, :PositiveElectrodeActiveMaterial)

    j0s = Array{Float64}(undef, 2)
    Rvols = Array{Float64}(undef, 2)

    F = FARADAY_CONSTANT

    for (i, elde) in enumerate(eldes)

        rate_func = model[elde].system.params[:reaction_rate_constant_func]
        cmax = model[elde].system[:maximum_concentration]
        # Eak       = model[elde].system[:activation_energy_of_reaction]
        vsa = model[elde].system[:volumetric_surface_area]

        Ea = hasproperty(model[elde].system.params, :activation_energy_of_diffusion) ?
            model[elde].system.params[:activation_energy_of_diffusion] :
            0.0

        temperature_dependence = model[elde].system[:setting_temperature_dependence]

        refT = get_reference_temperature(model[elde].system)
        T = refT

        c_a = 0.5 * cmax

        R0 = temperature_dependent(refT, rate_func(c_a, T, refT, cmax), Ea, temperature_dependence, refT)
        c_e = 1000.0
        activematerial = model[elde].system

        j0s[i] = reaction_rate_coefficient(R0, c_e, c_a, activematerial)

        # j0s[i] = reaction_rate_coefficient(R0, c_e, c_a, activematerial, c_a, c_e)

        Rvols[i] = j0s[i] * vsa / F

    end

    j0Ref = mean(j0s)
    RvolRef = mean(Rvols)

    if include_current_collectors(model)
        component_names = (:NegativeElectrodeCurrentCollector, :NegativeElectrodeActiveMaterial, :Electrolyte, :PositiveElectrodeActiveMaterial, :PositiveElectrodeCurrentCollector)
        cc_mapping = Dict(:NegativeElectrodeActiveMaterial => :NegativeElectrodeCurrentCollector, :PositiveElectrodeActiveMaterial => :PositiveElectrodeCurrentCollector)
    else
        component_names = (:NegativeElectrodeActiveMaterial, :Electrolyte, :PositiveElectrodeActiveMaterial)
    end

    volRefs = Dict()

    for name in component_names

        rep = model[name].domain.representation
        if rep isa MinimalTpfaGrid
            volRefs[name] = mean(rep.volumes)
        else
            volRefs[name] = mean(rep[:volumes])
        end

    end

    scalings = []

    scaling = (model_label = :Electrolyte, equation_label = :charge_conservation, value = F * volRefs[:Electrolyte] * RvolRef)
    push!(scalings, scaling)

    scaling = (model_label = :Electrolyte, equation_label = :mass_conservation, value = volRefs[:Electrolyte] * RvolRef)
    push!(scalings, scaling)

    for elde in eldes

        scaling = (model_label = elde, equation_label = :charge_conservation, value = F * volRefs[elde] * RvolRef)
        push!(scalings, scaling)

        if include_current_collectors(model)

            # We use the same scaling as for the coating multiplied by the conductivity ration
            cc = cc_mapping[elde]
            # The conductivities are cell vectors: divide one value of each, since `/` of two
            # vectors is a least-squares solve that returns a dense matrix of both lengths.
            coef = first(parameters[cc][:ElectronicConductivity]) / first(parameters[elde][:ElectronicConductivity])

            scaling = (model_label = cc, equation_label = :charge_conservation, value = F * coef * volRefs[elde] * RvolRef)
            push!(scalings, scaling)

        end

        rp = model[elde].system.discretization[:rp]
        volp = 4 / 3 * pi * rp^3

        coef = RvolRef * volp

        scaling = (model_label = elde, equation_label = :mass_conservation, value = coef)
        push!(scalings, scaling)
        scaling = (model_label = elde, equation_label = :solid_diffusion_bc, value = coef)
        push!(scalings, scaling)

        if model[elde] isa SEImodel

            vsa = model[elde].system[:volumetric_surface_area]
            L = model[elde].system[:InitialThickness]
            k = model[elde].system[:IonicConductivity]

            SEIVoltageDropRef = F * RvolRef / vsa * L / k

            scaling = (model_label = elde, equation_label = :sei_voltage_drop, value = SEIVoltageDropRef)
            push!(scalings, scaling)

            De = model[elde].system[:ElectronicDiffusionCoefficient]
            ce = model[elde].system[:InterstitialConcentration]

            # Keep the tolerance finite as growth decreases: thickness differences have a roundoff floor.
            # Use the initial film inventory per hour as the minimum flux reference, including at K = 0.
            params = model[elde].system.params
            hour = Jutul.si_unit("hour")
            film_inventory_rate = params[:StoichiometricCoefficient] * L / (params[:MolarVolume] * hour)
            sei_flux_scale = max(De * ce / L, film_inventory_rate)
            scaling = (model_label = elde, equation_label = :sei_mass_cons, value = sei_flux_scale)
            push!(scalings, scaling)

        end

        if has_ocp_hysteresis(model[elde])
            # The residual is a change of the dimensionless hysteresis state.
            push!(scalings, (model_label = elde, equation_label = :hysteresis, value = 1.0))
        end

    end

    return scalings

end


function setup_timesteps(
        input;
        kwargs...,
    )
    """
    	Method for setting up the timesteps from a json file object.
    """
    if hasproperty(input, :time_steps) && !isnothing(input.time_steps)
        return input.time_steps
    end

    cycling_protocol = input.cycling_protocol
    simulation_settings = input.simulation_settings

    protocol = cycling_protocol["Protocol"]

    if protocol == "CC"
        if cycling_protocol["TotalNumberOfCycles"] == 0

            if cycling_protocol["InitialControl"] == "discharging"
                rate = cycling_protocol["DRate"]
            else
                rate = cycling_protocol["CRate"]
            end

            con = Constants()
            totalTime = 1.1 * con.hour / rate

            dt = simulation_settings["TimeStepDuration"]

            if haskey(input.model_settings, "RampUp")
                nr = simulation_settings["RampUpSteps"]
                timesteps = compute_rampup_timesteps(totalTime, dt, nr)
            else
                # Set to false to use only regular dt steps for no-ramp CC.
                use_initial_half_step = true
                timesteps = use_initial_half_step ? [dt / 2] : Float64[]
                remaining_time = totalTime - sum(timesteps)
                n = Int64(floor(remaining_time / dt))
                append!(timesteps, repeat([dt], n))
                dt_final = totalTime - sum(timesteps)
                if dt_final > 0
                    push!(timesteps, dt_final)
                end
            end

        else

            ncycles = cycling_protocol["TotalNumberOfCycles"]
            DRate = cycling_protocol["DRate"]
            CRate = cycling_protocol["CRate"]

            con = Constants()

            totalTime = ncycles * 2 * (1 * con.hour / CRate + 1 * con.hour / DRate)

            dt = simulation_settings["TimeStepDuration"]
            n = Int64(floor(totalTime / dt))

            timesteps = repeat([dt], n)
        end

    elseif protocol == "CCCV"

        ncycles = cycling_protocol["TotalNumberOfCycles"]
        CRate = cycling_protocol["CRate"]
        # A charge-only sequence step (EndAfterConstantVoltage) has no discharge, and may have no DRate.
        DRate = get(cycling_protocol, "DRate", 0.0)

        con = Constants()

        discharge_time = DRate > 0 ? con.hour / DRate : 0.0
        totalTime = ncycles * 2.5 * (con.hour / CRate + discharge_time)

        dt = simulation_settings["TimeStepDuration"]

        if haskey(input.model_settings, "RampUp")
            nr = simulation_settings["RampUpSteps"]
            timesteps = compute_rampup_timesteps(totalTime, dt, nr)
        else
            n = Int64(floor(totalTime / dt))
            timesteps = repeat([dt], n)
        end

    elseif protocol == "Function"

        totalTime = cycling_protocol["TotalTime"]
        dt = simulation_settings["TimeStepDuration"]
        n = totalTime / dt
        timesteps = repeat([dt], Int64(floor(n)))

    elseif protocol == "InputCurrentSeries"

        # The time series defines the time steps directly
        series_times = Float64.(cycling_protocol["Times"])
        timesteps = diff(series_times)
        timesteps = timesteps[timesteps .> 0.0]

    elseif protocol == "Rest"

        totalTime = cycling_protocol["Duration"]
        dt = simulation_settings["TimeStepDuration"]
        if haskey(input.model_settings, "RampUp")
            nr = simulation_settings["RampUpSteps"]
            timesteps = compute_rampup_timesteps(totalTime, dt, nr)
        else
            n = Int64(floor(totalTime / dt))
            timesteps = repeat([dt], n)
            dt_final = totalTime - sum(timesteps)
            if dt_final > 0
                push!(timesteps, dt_final)
            end
        end

    elseif protocol == "Sequence"

        timesteps = Float64[]
        for step in cycling_protocol["Steps"]
            step_protocol = CyclingProtocol(
                merge(
                    Dict(
                        "InitialStateOfCharge" => get(cycling_protocol, "InitialStateOfCharge", 0.5),
                        "TotalNumberOfCycles" => get(step, "TotalNumberOfCycles", step["Protocol"] == "CCCV" ? 1 : 0),
                    ),
                    step,
                )
            )
            append!(timesteps, setup_timesteps((cycling_protocol = step_protocol, simulation_settings = simulation_settings, model_settings = input.model_settings)))
        end

    else

        error("Protocol $protocol not recognized")

    end

    return timesteps

end

function compute_rampup_timesteps(time::Real, dt::Real, n::Integer = 8)

    ind = collect(range(n, 1, step = -1))
    dt_init = [dt / 2^k for k in ind]
    cs_time = cumsum(dt_init)

    if any(cs_time .> time)
        dt_init = dt_init[cs_time .< time]
    end

    dt_left = time .- sum(dt_init)

    # Even steps
    dt_rem = dt * ones(floor(Int64, dt_left / dt))

    # Final ministep if present
    dt_final = time - sum(dt_init) - sum(dt_rem)

    # Less than to account for rounding errors leading to a very small
    # negative time-step.
    if dt_final <= 0
        dt_final = []
    end

    # Combined timesteps
    dT = [dt_init; dt_rem; dt_final]

    return dT
end
