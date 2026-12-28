export SequentialCalibrationParameter, SequentialParameterGroup
export sequential_parameter_catalog, print_sequential_parameter_catalog, create_clustered_parameter_groups
export evaluate_sequential_sensitivities, calibrate_sequential_group

"""
    SequentialCalibrationParameter

BattMo.jl representation of one short parameter name from the MATLAB
`ParamSetter`. A parameter may update one or more cell-parameter paths. The physical
bounds and the scaling of the optimization variable (`:log` or `:linear`) can be changed,
see `sequential_parameter_catalog`.
"""
mutable struct SequentialCalibrationParameter
    shortname::String
    paths::Vector{Vector{String}}
    lower_bound::Float64
    upper_bound::Float64
    scaling::Symbol
end

struct SequentialParameterGroup
    name::String
    parameters::Vector{String}
    mean_sensitivity::Float64
    priority::Int
end

"""
    sequential_parameter_catalog()
    sequential_parameter_catalog(shortnames)

Return the sequential calibration parameters and their cell-parameter paths.
Pass a collection of `shortnames` to return only those entries. Unknown names raise
a `KeyError`. Without an argument, return the full catalog.
The regional `elyte_bg_ne`, `elyte_bg_pe`, and `elyte_bg_sep` entries require a
regional dictionary under `Electrolyte.BruggemanCoefficient`; `elyte_bg` uses a scalar.
`ne_sigma` and `pe_sigma` are the electronic conductivities of the active materials. The
effective conductivity of a coating is (solid volume fraction)^b times the volume average of
its component conductivities, with b from `ne_bg` or `pe_bg`, so b alone can at most reach
that average; calibrate the conductivity to go beyond it, and not both with b.

The bounds of each entry are physical values. To use other bounds or another scaling,
change the entries and pass the catalog to `calibrate_sequential_group` or
`evaluate_sequential_sensitivities`. Each call returns a new catalog, for example:

```julia
catalog = sequential_parameter_catalog(["ne_vsa", "pe_vsa", "pe_D"])
catalog["ne_vsa"].lower_bound = 1.0e3
catalog["pe_vsa"].upper_bound = 1.0e11
catalog["pe_D"].upper_bound = 1.0e-13
catalog["pe_D"].scaling = :linear
result = calibrate_sequential_group(sim, t, voltage; catalog)
```

A `:linear` scaling suits bounds within a few decades. For wider bounds, keep `:log`, since
values near the lower bound are otherwise hard for the optimizer to resolve. Use
`print_sequential_parameter_catalog(catalog)` to show the entries.
"""
function sequential_parameter_catalog(shortnames = nothing)
    ne = "NegativeElectrode"
    pe = "PositiveElectrode"
    am = "ActiveMaterial"
    co = "Coating"

    catalog = Dict(
        "ne_j0" => SequentialCalibrationParameter(
            "ne_j0", [[ne, am, "ReactionRateConstant"]], 1.0e-13, 1.0e-6, :log,
        ),
        "pe_j0" => SequentialCalibrationParameter(
            "pe_j0", [[pe, am, "ReactionRateConstant"]], 1.0e-13, 1.0e-9, :log,
        ),
        "ne_vsa" => SequentialCalibrationParameter(
            "ne_vsa", [[ne, am, "VolumetricSurfaceArea"]], 1.0e5, 1.0e7, :log,
        ),
        "pe_vsa" => SequentialCalibrationParameter(
            "pe_vsa", [[pe, am, "VolumetricSurfaceArea"]], 1.0e4, 1.0e10, :log,
        ),
        "ne_bg" => SequentialCalibrationParameter(
            "ne_bg", [[ne, co, "BruggemanCoefficient"]], 1.0e-10, 10.0, :linear,
        ),
        "pe_bg" => SequentialCalibrationParameter(
            "pe_bg", [[pe, co, "BruggemanCoefficient"]], 1.0e-10, 10.0, :linear,
        ),
        "ne_sigma" => SequentialCalibrationParameter(
            "ne_sigma", [[ne, am, "ElectronicConductivity"]], 1.0e-1, 1.0e4, :log,
        ),
        "pe_sigma" => SequentialCalibrationParameter(
            "pe_sigma", [[pe, am, "ElectronicConductivity"]], 1.0e-3, 1.0e3, :log,
        ),
        "ne_D" => SequentialCalibrationParameter(
            "ne_D", [[ne, am, "DiffusionCoefficient"]], 1.0e-15, 1.0e-9, :log,
        ),
        "pe_D" => SequentialCalibrationParameter(
            "pe_D", [[pe, am, "DiffusionCoefficient"]], 1.0e-15, 1.0e-8, :log,
        ),
        "elyte_bg" => SequentialCalibrationParameter(
            "elyte_bg", [["Electrolyte", "BruggemanCoefficient"]], 1.0e-10, 10.0, :linear,
        ),
        "elyte_bg_ne" => SequentialCalibrationParameter(
            "elyte_bg_ne", [["Electrolyte", "BruggemanCoefficient", ne]], 1.0e-10, 10.0, :linear,
        ),
        "elyte_bg_pe" => SequentialCalibrationParameter(
            "elyte_bg_pe", [["Electrolyte", "BruggemanCoefficient", pe]], 1.0e-10, 10.0, :linear,
        ),
        "elyte_bg_sep" => SequentialCalibrationParameter(
            "elyte_bg_sep", [["Electrolyte", "BruggemanCoefficient", "Separator"]], 1.0e-10, 10.0, :linear,
        ),
    )
    if !isnothing(shortnames)
        catalog = Dict(name => catalog[name] for name in shortnames)
    end
    return catalog
end

"""
    print_sequential_parameter_catalog()
    print_sequential_parameter_catalog(catalog)

Print the bounds, scaling, and cell-parameter paths of the catalog entries, sorted by
shortname. The supplied catalog determines the entries and their customized bounds
and scaling. Without an argument, print the full default catalog of
`sequential_parameter_catalog()`.
"""
function print_sequential_parameter_catalog(catalog::AbstractDict = sequential_parameter_catalog())
    header = ["Shortname", "Lower bound", "Upper bound", "Scaling", "Cell parameter"]
    shortnames = sort!(collect(keys(catalog)))
    table = Matrix{Any}(undef, length(shortnames), length(header))
    for (i, shortname) in enumerate(shortnames)
        parameter = catalog[shortname]
        table[i, :] = [
            shortname,
            parameter.lower_bound,
            parameter.upper_bound,
            parameter.scaling,
            join((join(path, ".") for path in parameter.paths), ", "),
        ]
    end
    # Print every row and the full paths, also when the display is smaller than the table.
    return Jutul.PrettyTables.pretty_table(
        table;
        column_labels = header,
        title = "Sequential calibration parameters",
        alignment = [:l, :r, :r, :l, :l],
        fit_table_in_display_horizontally = false,
        fit_table_in_display_vertically = false,
    )
end

function select_sequential_parameters(catalog::AbstractDict)
    names = sort!(collect(keys(catalog)))
    isempty(names) && throw(ArgumentError("At least one sequential calibration parameter is required."))
    parameters = [catalog[name] for name in names]
    selected_paths = Dict{String, String}()
    for parameter in parameters
        for path in parameter.paths
            path_key = join(path, "/")
            if haskey(selected_paths, path_key)
                other = selected_paths[path_key]
                throw(
                    ArgumentError(
                        "Parameters $other and $(parameter.shortname) both update $(join(path, ".")).",
                    )
                )
            end
            selected_paths[path_key] = parameter.shortname
        end
    end
    return parameters
end

function sequential_parameter_value(cell_parameters, parameter)
    values = [get_nested_json_value(cell_parameters, path) for path in parameter.paths]
    value0 = first(values)
    if !all(value -> isapprox(value, value0), values)
        throw(
            ArgumentError(
                "Tied parameter $(parameter.shortname) has inconsistent initial values: $values",
            )
        )
    end
    return value0
end

function set_sequential_parameter!(cell_parameters, parameter, value)
    for path in parameter.paths
        set_nested_json_value!(cell_parameters, path, value)
    end
    return cell_parameters
end

function scale_sequential_parameter(parameter, value)
    if parameter.scaling == :log
        return log10(value)
    elseif parameter.scaling == :linear
        return value
    end
    throw(ArgumentError("Unsupported scaling $(parameter.scaling) for $(parameter.shortname)."))
end

function unscale_sequential_parameter(parameter, value)
    if parameter.scaling == :log
        return 10.0^value
    elseif parameter.scaling == :linear
        return value
    end
    throw(ArgumentError("Unsupported scaling $(parameter.scaling) for $(parameter.shortname)."))
end

function setup_sequential_calibration_case(X, sim, parameters; stepix = missing)
    for (parameter, value) in zip(parameters, X)
        physical_value = unscale_sequential_parameter(parameter, value)
        set_sequential_parameter!(sim.cell_parameters, parameter, physical_value)
    end

    input = (
        model_settings = sim.model.settings,
        cell_parameters = sim.cell_parameters,
        cycling_protocol = sim.cycling_protocol,
        simulation_settings = sim.settings,
        initial_state = sim.initial_state,
        time_steps = sim.time_steps,
    )
    grids, couplings = setup_grids_and_couplings(sim.model, input)
    model, model_parameters = setup_model!(
        sim.model, input, grids, couplings; T = eltype(X),
    )
    state0 = setup_initial_state(input, model)
    forces = setup_forces(model.multimodel)
    timesteps = setup_timesteps(input)
    if !ismissing(stepix)
        timesteps = timesteps[stepix]
    end
    return Jutul.JutulCase(
        model.multimodel,
        timesteps,
        forces;
        parameters = model_parameters,
        state0,
        input_data = input,
    )
end

function setup_sequential_problem(sim, t, voltage; catalog)
    parameters = select_sequential_parameters(catalog)
    calibration = VoltageCalibration(t, voltage, sim)
    physical_x0 = Float64[
        sequential_parameter_value(calibration.sim.cell_parameters, p) for p in parameters
    ]
    physical_lower = [p.lower_bound for p in parameters]
    physical_upper = [p.upper_bound for p in parameters]
    for i in eachindex(physical_x0)
        # A value that BFGS left at a bound can come back from the optimization coordinate
        # (log10 for log scaling) just outside it; clamp such round-off to the bound.
        for bound in (physical_lower[i], physical_upper[i])
            abs(physical_x0[i] - bound) <= 1.0e-6 * abs(bound) && (physical_x0[i] = bound)
        end
        physical_lower[i] <= physical_x0[i] <= physical_upper[i] || throw(
            ArgumentError(
                "Initial value $(physical_x0[i]) for $(parameters[i].shortname) is outside " *
                    "the bounds [$(physical_lower[i]), $(physical_upper[i])].",
            )
        )
    end
    x0 = [scale_sequential_parameter(p, x) for (p, x) in zip(parameters, physical_x0)]
    lower = [scale_sequential_parameter(p, x) for (p, x) in zip(parameters, physical_lower)]
    upper = [scale_sequential_parameter(p, x) for (p, x) in zip(parameters, physical_upper)]
    objective = setup_calibration_objective(calibration)
    setup_case(X, step_info = missing) =
        setup_sequential_calibration_case(X, calibration.sim, parameters)
    return (; calibration, parameters, x0, lower, upper, objective, setup_case)
end

"""
    evaluate_sequential_sensitivities(sim, t, voltage; catalog, kwargs...)

Evaluate the voltage objective and its adjoint gradient for the parameters in the
supplied catalog at their current values. Returned vectors follow sorted catalog keys.

`gradient` is the derivative with respect to the optimization variables: `log10(p)`
for log-scaled parameters and `p` for linear parameters. `normalized_gradient`
multiplies each derivative by its optimization-bound width, giving the derivative
with respect to coordinates normalized to the unit interval. `relative_gradient` is
p dJ/dp, the derivative with respect to ln(p): a 1 % increase of a parameter changes
the objective by about 0.01 times it, whatever its bounds and scaling. The parameters
and their bounds come from `catalog`, see `sequential_parameter_catalog`.

These are first derivatives at the current values, which vanish at any minimum. They
show which parameters to optimize first, not how well the data determine them: for
that, see `evaluate_calibration_hessian` and `identifiability_report`.
"""
function evaluate_sequential_sensitivities(
        sim, t, voltage;
        catalog,
        solver_settings = get_default_solver_settings(sim.model),
        backend_arg = (
            use_sparsity = false,
            di_sparse = true,
            single_step_sparsity = false,
            do_prep = true,
        ),
    )
    problem = setup_sequential_problem(sim, t, voltage; catalog)
    objective_value, gradient = solve_and_differentiate_for_calibration(
        problem.x0,
        problem.setup_case,
        problem.calibration,
        problem.objective,
        solver_settings;
        backend_arg,
    )
    normalized_gradient = gradient .* (problem.upper .- problem.lower)
    relative_gradient = similar(gradient)
    for (i, (parameter, x)) in enumerate(zip(problem.parameters, problem.x0))
        if parameter.scaling == :log
            # x = log10(p), so dJ/dln(p) = dJ/dx / ln(10)
            relative_gradient[i] = gradient[i] / log(10.0)
        else
            relative_gradient[i] = gradient[i] * unscale_sequential_parameter(parameter, x)
        end
    end
    return (;
        objective_value,
        gradient,
        normalized_gradient,
        relative_gradient,
        problem.x0,
        problem.lower,
        problem.upper,
    )
end

"""
    calibrate_sequential_group(sim, t, voltage; catalog, kwargs...)

Optimize one sequential parameter group with Jutul's bounded BFGS solver. The parameters
and their bounds come from the supplied group catalog, see `sequential_parameter_catalog`.
Returned vectors follow sorted catalog keys.

The optimizer keeps a limited-memory approximation of the Hessian. With `full_bfgs = true`
it keeps the full matrix instead, and the result has the final approximation in log10
coordinates as `bfgs_hessian`, see `bfgs_hessian`, otherwise `nothing`. Use it for the
last group, to compare the approximation with `evaluate_calibration_hessian` at the
calibrated values with `compare_hessians`.
"""
function calibrate_sequential_group(
        sim, t, voltage;
        catalog,
        solver_settings = get_default_solver_settings(sim.model),
        grad_tol = 1.0e-10,
        obj_change_tol = 1.0e-10,
        maxit = 100,
        print = 1,
        full_bfgs = false,
        backend_arg = (
            use_sparsity = false,
            di_sparse = true,
            single_step_sparsity = false,
            do_prep = true,
        ),
    )
    problem = setup_sequential_problem(sim, t, voltage; catalog)
    adjoint_cache = Dict()
    objective_gradient(x) = solve_and_differentiate_for_calibration(
        x,
        problem.setup_case,
        problem.calibration,
        problem.objective,
        solver_settings;
        adj_cache = adjoint_cache,
        backend_arg,
    )
    value, x, history = Jutul.LBFGS.box_bfgs(
        copy(problem.x0),
        objective_gradient,
        problem.lower,
        problem.upper;
        maximize = false,
        grad_tol,
        obj_change_tol,
        max_it = maxit,
        print,
        limited_memory = !full_bfgs,
        output_hessian = full_bfgs,
    )

    calibrated = deepcopy(sim.cell_parameters)
    for (parameter, parameter_value) in zip(problem.parameters, x)
        physical_value = unscale_sequential_parameter(parameter, parameter_value)
        set_sequential_parameter!(calibrated, parameter, physical_value)
    end
    approximation = nothing
    if full_bfgs
        approximation = bfgs_hessian(history, x, problem.lower, problem.upper, problem.parameters)
    end
    return (; value, x, history, cell_parameters = calibrated, initial = problem.x0, bfgs_hessian = approximation)
end

function sensitivity_groups(param_names, sensitivities, high_threshold, medium_threshold)
    abs_sensitivities = abs.(sensitivities)
    masks = (
        ("High_Sensitivity", abs_sensitivities .>= high_threshold),
        (
            "Medium_Sensitivity",
            (abs_sensitivities .>= medium_threshold) .&
                (abs_sensitivities .< high_threshold),
        ),
        ("Low_Sensitivity", abs_sensitivities .< medium_threshold),
    )
    groups = SequentialParameterGroup[]
    for (name, mask) in masks
        any(mask) || continue
        indices = findall(mask)
        sort!(indices; by = i -> abs_sensitivities[i], rev = true)
        priority = length(groups) + 1
        push!(
            groups, SequentialParameterGroup(
                name,
                param_names[indices],
                mean(abs_sensitivities[indices]),
                priority,
            )
        )
    end
    return groups
end

function magnitude_parameter_groups(param_names, sensitivities)
    abs_sensitivities = abs.(sensitivities)
    max_sensitivity = maximum(abs_sensitivities)
    if iszero(max_sensitivity)
        group_size = ceil(Int, length(param_names) / 3)
        groups = SequentialParameterGroup[]
        for (priority, indices) in enumerate(Iterators.partition(eachindex(param_names), group_size))
            selected = collect(indices)
            push!(
                groups, SequentialParameterGroup(
                    "Group_$priority", param_names[selected], 0.0, priority,
                )
            )
        end
        return groups
    end
    return sensitivity_groups(
        param_names, sensitivities, 0.2 * max_sensitivity, 0.01 * max_sensitivity,
    )
end

function physical_parameter_groups(param_names, sensitivities)
    domains = (
        ("Electrode_Kinetics", ["ne_vsa", "pe_vsa", "ne_j0", "pe_j0"]),
        ("Electrode_Transport", ["ne_bg", "pe_bg", "ne_sigma", "pe_sigma"]),
        ("Electrolyte_Transport", ["elyte_bg", "elyte_bg_ne", "elyte_bg_pe", "elyte_bg_sep"]),
        ("Solid_Diffusion", ["ne_D", "pe_D"]),
    )
    abs_sensitivities = abs.(sensitivities)
    groups = SequentialParameterGroup[]
    grouped = Set{String}()
    for (name, domain_parameters) in domains
        indices = findall(parameter -> parameter in domain_parameters, param_names)
        isempty(indices) && continue
        union!(grouped, param_names[indices])
        push!(
            groups, SequentialParameterGroup(
                name, param_names[indices], mean(abs_sensitivities[indices]), 0,
            )
        )
    end
    indices = findall(parameter -> !(parameter in grouped), param_names)
    if !isempty(indices)
        push!(
            groups, SequentialParameterGroup(
                "Ungrouped", param_names[indices], mean(abs_sensitivities[indices]), 0,
            )
        )
    end
    sort!(groups; by = group -> group.mean_sensitivity, rev = true)
    return [
        SequentialParameterGroup(group.name, group.parameters, group.mean_sensitivity, i)
            for (i, group) in enumerate(groups)
    ]
end

function hybrid_parameter_groups(param_names, sensitivities)
    abs_sensitivities = abs.(sensitivities)
    sensitivity_ratio = maximum(abs_sensitivities) /
        (minimum(abs_sensitivities) + eps(Float64))
    if sensitivity_ratio > 1000
        log_sensitivities = log10.(abs_sensitivities .+ eps(Float64))
        high_threshold = 10.0^quantile(log_sensitivities, 0.7)
        medium_threshold = 10.0^quantile(log_sensitivities, 0.3)
    else
        high_threshold = quantile(abs_sensitivities, 0.7)
        medium_threshold = quantile(abs_sensitivities, 0.3)
    end
    return sensitivity_groups(
        param_names, sensitivities, high_threshold, medium_threshold,
    )
end

"""
    create_clustered_parameter_groups(catalog, sensitivities; strategy=:hybrid_adaptive)

Create sequential optimization groups using the strategies from the MATLAB
`createClusteredParameterGroups` helper. Sensitivities must follow sorted catalog keys,
as returned by `evaluate_sequential_sensitivities`.
"""
function create_clustered_parameter_groups(
        catalog::AbstractDict, sensitivities;
        strategy = :hybrid_adaptive,
    )
    names = sort!(collect(keys(catalog)))
    length(names) == length(sensitivities) ||
        throw(ArgumentError("Parameter names and sensitivities must have equal length."))
    all(isfinite, sensitivities) || throw(ArgumentError("Sensitivities must be finite."))
    isempty(names) && return SequentialParameterGroup[]

    if strategy == :magnitude
        return magnitude_parameter_groups(names, sensitivities)
    elseif strategy == :physical
        return physical_parameter_groups(names, sensitivities)
    elseif strategy == :hybrid_adaptive
        return hybrid_parameter_groups(names, sensitivities)
    else
        throw(ArgumentError("Unknown grouping strategy: $strategy"))
    end
end
