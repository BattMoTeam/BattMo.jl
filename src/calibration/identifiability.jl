export finite_difference_hessian, evaluate_calibration_hessian, evaluate_output_sensitivities
export check_calibration_gradient, identifiability_report, print_identifiability_report
export bfgs_hessian, compare_hessians

# Identifiability of calibration parameters from the Hessian of the calibration objective, ported from the
# MATLAB scripts of the Schmitt et al. (2026) graphite/LNMO publication (scripts/high-rate-calibration).
# All analyses use q = log10(p) for every parameter, whatever its scaling in the catalog, so that the results
# depend neither on the bounds nor on the units. The objective is the time-averaged squared voltage error of
# `setup_calibration_objective`, not normalized.

const DEFAULT_IDENTIFIABILITY_STEP = 1.0e-3

const IDENTIFIABILITY_BACKEND = (
    use_sparsity = false,
    di_sparse = true,
    single_step_sparsity = false,
    do_prep = true,
)

"""
    finite_difference_hessian(objective_gradient, x, lower, upper; steps)

Hessian of an objective by finite differences of its gradient, as `calculateFDHessian` of the MATLAB
scripts of Schmitt et al. (2026). `objective_gradient(x)` returns the objective value and its gradient.
For each step `h` in `steps`, column `j` is the central difference `(g(x + h eⱼ) - g(x - h eⱼ)) / 2h` when
both points lie within `[lower, upper]`, and otherwise the second-order one-sided difference
`(-3g(x) + 4g(x + h eⱼ) - g(x + 2h eⱼ)) / 2h` or its mirror image.

Returns a named tuple with
- `hessians`: the symmetrized Hessian of each step, along the third dimension;
- `steps`, and `schemes`: `:central`, `:forward` or `:backward` for each parameter and step;
- `asymmetry`: ‖H - Hᵀ‖/‖H‖ of each Hessian before symmetrization, a measure of its error;
- `step_change`: ‖Hₖ - Hₖ₋₁‖/‖Hₖ‖ between consecutive steps, `NaN` for the first;
- `value` and `gradient` at `x`, and `evaluations`, the number of gradient evaluations.

The norms are Frobenius norms. A Hessian that changes little between steps and has a small asymmetry is
converged in the step.
"""
function finite_difference_hessian(objective_gradient, x, lower, upper; steps)
    n = length(x)
    if length(lower) != n || length(upper) != n
        throw(ArgumentError("x, lower and upper must have the same length."))
    end
    if !all(lower .<= x .<= upper)
        throw(ArgumentError("x must lie within [lower, upper]."))
    end
    if isempty(steps) || !all(h -> isfinite(h) && h > 0, steps)
        throw(ArgumentError("Steps must be positive and finite, and at least one is required."))
    end
    x = collect(Float64, x)
    value, gradient = objective_gradient(copy(x))
    gradient = collect(Float64, gradient)

    function shifted_gradient(j, offset)
        y = copy(x)
        y[j] += offset
        return collect(Float64, last(objective_gradient(y)))
    end

    nsteps = length(steps)
    hessians = zeros(n, n, nsteps)
    schemes = Matrix{Symbol}(undef, n, nsteps)
    asymmetry = zeros(nsteps)
    step_change = fill(NaN, nsteps)
    evaluations = 1
    for (k, h) in enumerate(steps)
        raw = zeros(n, n)
        for j in 1:n
            if x[j] - h >= lower[j] && x[j] + h <= upper[j]
                raw[:, j] = (shifted_gradient(j, h) - shifted_gradient(j, -h)) / (2h)
                schemes[j, k] = :central
            elseif x[j] + 2h <= upper[j]
                raw[:, j] = (-3 * gradient + 4 * shifted_gradient(j, h) - shifted_gradient(j, 2h)) / (2h)
                schemes[j, k] = :forward
            elseif x[j] - 2h >= lower[j]
                raw[:, j] = (3 * gradient - 4 * shifted_gradient(j, -h) + shifted_gradient(j, -2h)) / (2h)
                schemes[j, k] = :backward
            else
                throw(ArgumentError("No finite-difference stencil for parameter $j fits within its bounds with step $h."))
            end
            evaluations += 2
        end
        hessian = (raw + raw') / 2
        hessians[:, :, k] = hessian
        asymmetry[k] = LinearAlgebra.norm(raw - raw') / max(LinearAlgebra.norm(raw), eps())
        if k > 1
            step_change[k] = LinearAlgebra.norm(hessian - hessians[:, :, k - 1]) / max(LinearAlgebra.norm(hessian), eps())
        end
    end
    return (; hessians, steps = collect(Float64, steps), schemes, asymmetry, step_change, value, gradient, evaluations)
end

# The optimization variable x of a catalog parameter is log10(p) for log scaling and p for linear scaling.
function optimization_coordinate(parameter, q)
    if parameter.scaling == :log
        return q
    end
    return scale_sequential_parameter(parameter, 10.0^q)
end

# dx/dq for q = log10(p)
function optimization_coordinate_derivative(parameter, q)
    if parameter.scaling == :log
        return 1.0
    end
    return 10.0^q * log(10.0)
end

function log10_bound(bound)
    if bound > 0
        return log10(bound)
    end
    return -Inf
end

function at_physical_bound(value, lower, upper)
    # The tolerance of the clamping in setup_sequential_problem
    return isapprox(value, lower; rtol = 1.0e-6) || isapprox(value, upper; rtol = 1.0e-6)
end

function identifiability_problem(sim, t, voltage; catalog)
    problem = setup_sequential_problem(sim, t, voltage; catalog)
    parameters = problem.parameters
    names = [parameter.shortname for parameter in parameters]
    values = [unscale_sequential_parameter(parameter, x) for (parameter, x) in zip(parameters, problem.x0)]
    for (name, value) in zip(names, values)
        if !(value > 0)
            throw(ArgumentError("$name = $value: the analysis uses log10 coordinates and needs a positive value."))
        end
    end
    physical_lower = [parameter.lower_bound for parameter in parameters]
    physical_upper = [parameter.upper_bound for parameter in parameters]
    return (;
        problem,
        parameters,
        names,
        values,
        q = log10.(values),
        lower = log10_bound.(physical_lower),
        upper = log10_bound.(physical_upper),
        at_bound = at_physical_bound.(values, physical_lower, physical_upper),
    )
end

function identifiability_metadata(setup)
    return (; setup.names, setup.values, setup.q, setup.lower, setup.upper, setup.at_bound, coordinates = "log10")
end

# The objective and, with `gradient = true`, its adjoint gradient with respect to q = log10(p).
function identifiability_objective_gradient(setup, solver_settings, backend_arg; gradient = true)
    (; problem, parameters) = setup
    adjoint_cache = Dict()
    function objective_gradient(q)
        x = [optimization_coordinate(parameter, qi) for (parameter, qi) in zip(parameters, q)]
        value, g = solve_and_differentiate_for_calibration(
            x,
            problem.setup_case,
            problem.calibration,
            problem.objective,
            solver_settings;
            adj_cache = adjoint_cache,
            backend_arg,
            gradient,
        )
        if !gradient
            return (value, missing)
        end
        dxdq = [optimization_coordinate_derivative(parameter, qi) for (parameter, qi) in zip(parameters, q)]
        return (value, g .* dxdq)
    end
    return objective_gradient
end

# The simulation at the calibrated values of `vc`, or at its current values if it was not solved, and a catalog
# of its free parameters, named by their joined paths.
function identifiability_setup(vc::VoltageCalibration)
    if isempty(vc.parameter_targets)
        throw(ArgumentError("No free parameters set, see free_calibration_parameter!."))
    end
    sim = deepcopy(vc.sim)
    catalog = Dict{String, SequentialCalibrationParameter}()
    for (path, target) in vc.parameter_targets
        name = join(path, ".")
        if !ismissing(vc.calibrated_cell_parameters)
            set_nested_json_value!(sim.cell_parameters, path, get_nested_json_value(vc.calibrated_cell_parameters, path))
        end
        value = get_nested_json_value(sim.cell_parameters, path)
        if !(value isa Real)
            throw(ArgumentError("$name is not a scalar: only scalar parameters are supported."))
        end
        catalog[name] = SequentialCalibrationParameter(name, [path], target.vmin, target.vmax, :log)
    end
    return (sim, catalog)
end

"""
    evaluate_calibration_hessian(sim, t, voltage; catalog, steps = [1.0e-3], solver_settings, backend_arg)
    evaluate_calibration_hessian(vc::VoltageCalibration; steps = [1.0e-3], solver_settings, backend_arg)

Hessian of the calibration objective by finite differences of adjoint gradients, see
`finite_difference_hessian`. The first form takes the parameters of `catalog` (see
`sequential_parameter_catalog`) at their values in `sim`, the second the free parameters of `vc` at their
calibrated values. The objective is the time-averaged squared voltage error of the calibration, in V².

The coordinates are q = log10(p) for every parameter, whatever its scaling in the catalog, so the Hessian
depends neither on the bounds nor on units, and `steps` are in decades. The steps should give the same Hessian:
compare them with `asymmetry` and `step_change` before relying on one. A gradient takes one forward and one
adjoint simulation, and each step needs two per parameter.

Returns the named tuple of `finite_difference_hessian`, with `names`, the physical `values`, `q`, the log10
bounds `lower` and `upper`, and `at_bound`, which marks the parameters at a bound. Pass it to
`identifiability_report`.
"""
function evaluate_calibration_hessian(
        sim, t, voltage;
        catalog,
        steps = [DEFAULT_IDENTIFIABILITY_STEP],
        solver_settings = get_default_solver_settings(sim.model),
        backend_arg = IDENTIFIABILITY_BACKEND,
    )
    # The parameter functions are called directly: run in the latest world, as solve(::Simulation) does.
    return Base.invokelatest(
        evaluate_calibration_hessian_impl, sim, t, voltage, catalog, steps, solver_settings, backend_arg,
    )
end

function evaluate_calibration_hessian(vc::VoltageCalibration; kwarg...)
    sim, catalog = identifiability_setup(vc)
    return evaluate_calibration_hessian(sim, vc.t, vc.v; catalog, kwarg...)
end

function evaluate_calibration_hessian_impl(sim, t, voltage, catalog, steps, solver_settings, backend_arg)
    setup = identifiability_problem(sim, t, voltage; catalog)
    objective_gradient = identifiability_objective_gradient(setup, solver_settings, backend_arg)
    result = finite_difference_hessian(objective_gradient, setup.q, setup.lower, setup.upper; steps)
    return merge(identifiability_metadata(setup), result)
end

"""
    evaluate_output_sensitivities(sim, t, voltage; catalog, step = 1.0e-3, solver_settings)
    evaluate_output_sensitivities(vc::VoltageCalibration; step = 1.0e-3, solver_settings)

Sensitivities of the simulated voltage to q = log10(p) of each parameter, dV/dq in V per decade, by central
finite differences of forward simulations, or second-order one-sided differences near a bound. They need no
adjoint: two forward simulations per parameter. The arguments are as for `evaluate_calibration_hessian`.

The sensitivities are evaluated at the times of the simulation ministeps, which the objective uses, with
`weight` the share of each in the time average. They give
- the Gauss-Newton Hessian `hessian` = 2 Sᵀ W S of the objective, which leaves out the curvature of the
  voltage weighted by the residual and is therefore positive semi-definite. It equals the full Hessian when the
  model fits the data exactly, and its difference to `evaluate_calibration_hessian` shows the effect of the
  misfit, see `compare_hessians`;
- the gradient -2 Sᵀ W r, with `residual` r the observed minus the simulated voltage;
- when in the data each parameter acts on the voltage, see `plot_output_sensitivities`.

The result has the fields of `evaluate_calibration_hessian`, with the Hessian also as `hessians` and
`steps = [step]`, so that `identifiability_report` and `compare_hessians` accept it.
"""
function evaluate_output_sensitivities(
        sim, t, voltage;
        catalog,
        step = DEFAULT_IDENTIFIABILITY_STEP,
        solver_settings = get_default_solver_settings(sim.model),
    )
    # The parameter functions are called directly: run in the latest world, as solve(::Simulation) does.
    return Base.invokelatest(evaluate_output_sensitivities_impl, sim, t, voltage, catalog, step, solver_settings)
end

function evaluate_output_sensitivities(vc::VoltageCalibration; kwarg...)
    sim, catalog = identifiability_setup(vc)
    return evaluate_output_sensitivities(sim, vc.t, vc.v; catalog, kwarg...)
end

# Voltage, time and weight of each ministep, as setup_calibration_objective uses them.
function objective_voltage_series(packed, total_time)
    n = length(packed.states)
    time = zeros(n)
    voltage = zeros(n)
    weight = zeros(n)
    for i in 1:n
        state = packed.states[i]
        info = packed.step_infos[i]
        time[i] = state[:Control][:Controller].time
        voltage[i] = state[:Control][:ElectricPotential][1]
        dt = info[:dt]
        # The last ministep also covers the data after the final simulated time.
        if info[:substep_global] == info[:Nsubstep_global]
            dt = max(dt, total_time - time[i])
        end
        weight[i] = dt / total_time
    end
    return (; time, voltage, weight)
end

function evaluate_output_sensitivities_impl(sim, t, voltage, catalog, h, solver_settings)
    if !(isfinite(h) && h > 0)
        throw(ArgumentError("The step must be positive and finite."))
    end
    setup = identifiability_problem(sim, t, voltage; catalog)
    (; problem, parameters, q, lower, upper) = setup
    calibration = problem.calibration
    total_time = calibration.t[end]

    function simulate_voltage(qv)
        x = [optimization_coordinate(parameter, qi) for (parameter, qi) in zip(parameters, qv)]
        case = problem.setup_case(x)
        packed = simulate_battmo_case_for_calibration(calibration, case, solver_settings)
        return objective_voltage_series(packed, total_time)
    end

    base = simulate_voltage(q)
    observed = get_1d_interpolator(calibration.t, calibration.v; cap_endpoints = true).(base.time)

    # A perturbed simulation can take other ministeps: interpolate it to those of the base simulation.
    function shifted_voltage(j, offset)
        qv = copy(q)
        qv[j] += offset
        series = simulate_voltage(qv)
        if series.time == base.time
            return series.voltage
        end
        return get_1d_interpolator(series.time, series.voltage; cap_endpoints = true).(base.time)
    end

    n = length(q)
    sensitivities = zeros(length(base.time), n)
    schemes = Vector{Symbol}(undef, n)
    for j in 1:n
        if q[j] - h >= lower[j] && q[j] + h <= upper[j]
            sensitivities[:, j] = (shifted_voltage(j, h) - shifted_voltage(j, -h)) / (2h)
            schemes[j] = :central
        elseif q[j] + 2h <= upper[j]
            sensitivities[:, j] = (-3 * base.voltage + 4 * shifted_voltage(j, h) - shifted_voltage(j, 2h)) / (2h)
            schemes[j] = :forward
        elseif q[j] - 2h >= lower[j]
            sensitivities[:, j] = (3 * base.voltage - 4 * shifted_voltage(j, -h) + shifted_voltage(j, -2h)) / (2h)
            schemes[j] = :backward
        else
            throw(ArgumentError("No finite-difference stencil for $(setup.names[j]) fits within its bounds with step $h."))
        end
    end
    residual = observed - base.voltage
    value = sum(base.weight .* residual .^ 2)
    gradient = -2 * (sensitivities' * (base.weight .* residual))
    hessian = 2 * (sensitivities' * (base.weight .* sensitivities))
    hessian = (hessian + hessian') / 2
    return merge(
        identifiability_metadata(setup),
        (;
            time = base.time,
            weight = base.weight,
            voltage = base.voltage,
            observed,
            residual,
            sensitivities,
            schemes,
            value,
            gradient,
            hessian,
            hessians = reshape(hessian, n, n, 1),
            steps = [Float64(h)],
        ),
    )
end

"""
    check_calibration_gradient(sim, t, voltage; catalog, steps, solver_settings, backend_arg)
    check_calibration_gradient(vc::VoltageCalibration; steps, solver_settings, backend_arg)

Compare the adjoint gradient of the calibration objective with finite differences of the objective, in
q = log10(p) and for each of `steps` (decades, default `[1.0e-1, 1.0e-2, 1.0e-3, 1.0e-4, 1.0e-5]`), as
`compareAdjointAndFiniteDifferenceGradients` of the MATLAB scripts of Schmitt et al. (2026). The differences are
central, or second-order one-sided near a bound. The arguments are as for `evaluate_calibration_hessian`.

Prints a table and returns `names`, the physical `values`, `adjoint`, `finite_difference` and `relative_error`
(one column per step), `steps` and `schemes`. The relative error is |FD - adjoint| / max(|FD|, |adjoint|),
`NaN` when both are zero. It should fall with the step until the error of the simulations takes over.
"""
function check_calibration_gradient(
        sim, t, voltage;
        catalog,
        steps = [1.0e-1, 1.0e-2, 1.0e-3, 1.0e-4, 1.0e-5],
        solver_settings = get_default_solver_settings(sim.model),
        backend_arg = IDENTIFIABILITY_BACKEND,
    )
    # The parameter functions are called directly: run in the latest world, as solve(::Simulation) does.
    return Base.invokelatest(
        check_calibration_gradient_impl, sim, t, voltage, catalog, steps, solver_settings, backend_arg,
    )
end

function check_calibration_gradient(vc::VoltageCalibration; kwarg...)
    sim, catalog = identifiability_setup(vc)
    return check_calibration_gradient(sim, vc.t, vc.v; catalog, kwarg...)
end

function check_calibration_gradient_impl(sim, t, voltage, catalog, steps, solver_settings, backend_arg)
    if isempty(steps) || !all(h -> isfinite(h) && h > 0, steps)
        throw(ArgumentError("Steps must be positive and finite, and at least one is required."))
    end
    setup = identifiability_problem(sim, t, voltage; catalog)
    (; q, lower, upper, names) = setup
    objective_gradient = identifiability_objective_gradient(setup, solver_settings, backend_arg)
    objective = identifiability_objective_gradient(setup, solver_settings, backend_arg; gradient = false)
    value, adjoint = objective_gradient(q)

    function shifted_value(j, offset)
        qv = copy(q)
        qv[j] += offset
        return first(objective(qv))
    end

    n = length(q)
    nsteps = length(steps)
    finite_difference = zeros(n, nsteps)
    schemes = Matrix{Symbol}(undef, n, nsteps)
    for (k, h) in enumerate(steps)
        for j in 1:n
            if q[j] - h >= lower[j] && q[j] + h <= upper[j]
                finite_difference[j, k] = (shifted_value(j, h) - shifted_value(j, -h)) / (2h)
                schemes[j, k] = :central
            elseif q[j] + 2h <= upper[j]
                finite_difference[j, k] = (-3 * value + 4 * shifted_value(j, h) - shifted_value(j, 2h)) / (2h)
                schemes[j, k] = :forward
            elseif q[j] - 2h >= lower[j]
                finite_difference[j, k] = (3 * value - 4 * shifted_value(j, -h) + shifted_value(j, -2h)) / (2h)
                schemes[j, k] = :backward
            else
                throw(ArgumentError("No finite-difference stencil for $(names[j]) fits within its bounds with step $h."))
            end
        end
    end
    relative_error = fill(NaN, n, nsteps)
    for k in 1:nsteps, j in 1:n
        scale = max(abs(finite_difference[j, k]), abs(adjoint[j]))
        if scale > 0
            relative_error[j, k] = abs(finite_difference[j, k] - adjoint[j]) / scale
        end
    end

    header = ["Parameter", "Adjoint"]
    table = Matrix{Any}(undef, n, 2 + 2 * nsteps)
    for j in 1:n
        table[j, 1] = names[j]
        table[j, 2] = format_identifiability_number(adjoint[j])
    end
    for (k, h) in enumerate(steps)
        push!(header, "FD, step $(format_identifiability_number(h))", "Rel. error")
        for j in 1:n
            table[j, 1 + 2k] = format_identifiability_number(finite_difference[j, k])
            table[j, 2 + 2k] = format_identifiability_number(relative_error[j, k])
        end
    end
    print_identifiability_table(table, header, "Adjoint and finite-difference gradients, dJ/dlog10(p) in V²")
    return (; names, setup.values, adjoint, finite_difference, relative_error, steps = collect(Float64, steps), schemes, value)
end

function hessian_step_index(steps, step)
    if isnothing(step)
        if length(steps) != 1
            throw(ArgumentError("The Hessian has $(length(steps)) steps, $(steps): choose one with `step`."))
        end
        return 1
    end
    k = findfirst(s -> isapprox(s, step; rtol = 1.0e-12), steps)
    if isnothing(k)
        throw(ArgumentError("Step $step is not one of the steps of the Hessian, $(steps)."))
    end
    return k
end

function positive_halfwidth(objective_increase, curvature)
    if curvature > 0
        return sqrt(2 * objective_increase / curvature)
    end
    return Inf
end

"""
    identifiability_report(hessian; step = nothing, rmse_increase = 1.0e-3)

How well the data determine the parameters, from a Hessian of the calibration objective at a fitted point,
such as that of `evaluate_calibration_hessian` or `evaluate_output_sensitivities`. When the Hessian has several
steps, choose one with `step`.

The objective J is the time-averaged squared voltage error, so the RMSE is √J. In the quadratic model
J(q* + δ) = J* + ½ δᵀHδ, with q = log10(p), the report gives how far the parameters can move while the RMSE rises
by at most `rmse_increase` (V), which is an objective increase ΔJ = (√J* + rmse_increase)² - J*:
- along eigenvector k of H: ±√(2ΔJ/λₖ) decades (`mode_halfwidth`);
- for parameter j with the others fixed: ±√(2ΔJ/Hⱼⱼ) (`conditional_halfwidth`);
- for parameter j with the others refitted: ±√(2ΔJ (H⁻¹)ⱼⱼ) (`profile_halfwidth`).
Their ratio, `compensation`, shows how much the other parameters make up for a change of parameter j.
`correlation` is the correlation matrix of H⁻¹. `rmse_increase` scales all widths by one factor; the
eigenvectors and correlations do not depend on it. Widths are `Inf` along directions without positive
curvature.

Parameters at a bound are left out (`bound_names`): the fit is not at a minimum in them, so the curvature there
says nothing about how well the data determine them. Widen the bound or fix the parameter, and recalibrate.
The gradient of the other parameters gives the Newton step -H⁻¹g to the minimum of the quadratic model and the
objective decrease it predicts, ½gᵀH⁻¹g. When that decrease exceeds ΔJ, the point is too far from a minimum for
the widths to hold.

Eigenvectors are the columns of `eigenvectors`, in ascending order of eigenvalue, each signed so that its
largest component is positive. Print the report with `print_identifiability_report` and plot the eigenvectors
with `plot_hessian_eigenvectors`.
"""
function identifiability_report(hessian; step = nothing, rmse_increase = 1.0e-3)
    if !(isfinite(rmse_increase) && rmse_increase > 0)
        throw(ArgumentError("rmse_increase must be positive and finite."))
    end
    k = hessian_step_index(hessian.steps, step)
    free = .!hessian.at_bound
    if !any(free)
        throw(ArgumentError("All parameters are at a bound: there is nothing to analyse."))
    end
    H = hessian.hessians[free, free, k]
    H = (H + H') / 2
    g = hessian.gradient[free]
    rmse = sqrt(max(hessian.value, 0.0))
    objective_increase = (rmse + rmse_increase)^2 - rmse^2

    decomposition = LinearAlgebra.eigen(LinearAlgebra.Symmetric(H))
    eigenvalues = decomposition.values
    eigenvectors = Matrix(decomposition.vectors)
    for m in axes(eigenvectors, 2)
        i = argmax(abs.(eigenvectors[:, m]))
        if eigenvectors[i, m] < 0
            eigenvectors[:, m] .*= -1
        end
    end
    mode_halfwidth = positive_halfwidth.(objective_increase, eigenvalues)
    conditional_halfwidth = positive_halfwidth.(objective_increase, LinearAlgebra.diag(H))

    nfree = count(free)
    if all(>(0), eigenvalues)
        covariance = eigenvectors * LinearAlgebra.Diagonal(1 ./ eigenvalues) * eigenvectors'
        deviation = sqrt.(LinearAlgebra.diag(covariance))
        profile_halfwidth = sqrt.(2 * objective_increase .* LinearAlgebra.diag(covariance))
        correlation = covariance ./ (deviation * deviation')
        newton_step = -(covariance * g)
        predicted_decrease = LinearAlgebra.dot(g, covariance * g) / 2
        condition_number = eigenvalues[end] / eigenvalues[1]
    else
        profile_halfwidth = fill(Inf, nfree)
        correlation = fill(NaN, nfree, nfree)
        newton_step = fill(NaN, nfree)
        predicted_decrease = NaN
        condition_number = Inf
    end
    return (;
        names = hessian.names[free],
        bound_names = hessian.names[hessian.at_bound],
        values = hessian.values[free],
        q = hessian.q[free],
        step = hessian.steps[k],
        rmse,
        rmse_increase,
        objective_increase,
        hessian = H,
        eigenvalues,
        eigenvectors,
        mode_halfwidth,
        conditional_halfwidth,
        profile_halfwidth,
        compensation = profile_halfwidth ./ conditional_halfwidth,
        correlation,
        condition_number,
        gradient = g,
        newton_step,
        predicted_decrease,
    )
end

function format_identifiability_number(value; digits = 3)
    if isfinite(value)
        return string(round(value; sigdigits = digits))
    end
    return string(value)
end

function print_identifiability_table(table, header, title)
    return Jutul.PrettyTables.pretty_table(
        table;
        column_labels = header,
        title,
        alignment = vcat([:l], fill(:r, length(header) - 1)),
        fit_table_in_display_horizontally = false,
        fit_table_in_display_vertically = false,
    )
end

"""
    print_identifiability_report(report)

Print an `identifiability_report`: the parameters with their widths in decades and as factors, the eigenvectors
with their eigenvalues and widths, the correlation matrix, and the check of the Newton step.
"""
function print_identifiability_report(report)
    milli = Jutul.si_unit("milli")
    fmt = format_identifiability_number
    println(
        "Identifiability in log10 coordinates, finite-difference step $(fmt(report.step)) decades. RMSE $(fmt(report.rmse / milli; digits = 4)) mV; ",
        "widths for an RMSE increase of $(fmt(report.rmse_increase / milli)) mV (objective increase $(fmt(report.objective_increase)) V²).",
    )
    if !isempty(report.bound_names)
        println(
            "Left out, at a bound: $(join(report.bound_names, ", ")). The fit is not at a minimum in them: widen the bound ",
            "or fix the parameter, and recalibrate.",
        )
    end

    n = length(report.names)
    header = [
        "Parameter", "Value", "Gradient", "Others fixed ± dec", "Factor", "Others refitted ± dec", "Factor", "Ratio",
    ]
    table = Matrix{Any}(undef, n, length(header))
    for j in 1:n
        table[j, :] = [
            report.names[j],
            fmt(report.values[j]),
            fmt(report.gradient[j]),
            fmt(report.conditional_halfwidth[j]),
            fmt(10.0^report.conditional_halfwidth[j]),
            fmt(report.profile_halfwidth[j]),
            fmt(10.0^report.profile_halfwidth[j]),
            fmt(report.compensation[j]),
        ]
    end
    print_identifiability_table(table, header, "Parameters: half-widths in decades and as factors (×/÷)")

    header = vcat(["Parameter"], ["Mode $m" for m in 1:n])
    table = Matrix{Any}(undef, n + 2, n + 1)
    for i in 1:n
        table[i, 1] = report.names[i]
        table[i, 2:end] = [fmt(report.eigenvectors[i, m]; digits = 2) for m in 1:n]
    end
    table[n + 1, 1] = "Eigenvalue"
    table[n + 1, 2:end] = [fmt(value) for value in report.eigenvalues]
    table[n + 2, 1] = "± decades"
    table[n + 2, 2:end] = [fmt(width) for width in report.mode_halfwidth]
    print_identifiability_table(table, header, "Eigenvectors of the Hessian, ascending eigenvalue (condition number $(fmt(report.condition_number)))")

    header = vcat([""], report.names)
    table = Matrix{Any}(undef, n, n + 1)
    for i in 1:n
        table[i, 1] = report.names[i]
        table[i, 2:end] = [fmt(report.correlation[i, j]; digits = 2) for j in 1:n]
    end
    print_identifiability_table(table, header, "Correlation of the parameters, from the inverse Hessian")

    if isnan(report.predicted_decrease)
        println("The Hessian is not positive definite: no Newton step, and the refitted widths are not defined.")
    else
        println(
            "Newton step to the minimum of the quadratic model: ", join(fmt.(report.newton_step), ", "),
            " decades; predicted objective decrease $(fmt(report.predicted_decrease)) V², ",
            "$(fmt(report.predicted_decrease / report.objective_increase)) times the objective increase of the widths.",
        )
        if report.predicted_decrease > report.objective_increase
            println("The point is too far from a minimum for the widths to hold: continue the calibration first.")
        end
    end
    return nothing
end

"""
    bfgs_hessian(history, x, lower, upper, parameters)
    bfgs_hessian(vc::VoltageCalibration)

The Hessian approximated by a BFGS run, in q = log10(p) as `evaluate_calibration_hessian` gives it, for
`compare_hessians`. As `calculateBFGSHessian` of the MATLAB scripts of Schmitt et al. (2026). The run must keep
the full matrix, `Jutul.LBFGS.box_bfgs(...; limited_memory = false, output_hessian = true)`, as
`calibrate_sequential_group(...; full_bfgs = true)` and
`solve(vc; limited_memory = false, output_hessian = true)` do. `history.hess[end]` is the final inverse Hessian
in the unit box of `[lower, upper]`, the bounds of the optimization variables `x` (log10(p) or p, see
`sequential_parameter_catalog`) of the catalog entries `parameters`.

Returns `names`, `hessian`, `q` and `updates`, the number of updates since the matrix was last reset.
BFGS learns the curvature along the steps that the optimizer took, so the matrix is least reliable along the
directions in which the objective is flattest. The conversion assumes a zero gradient, as at an interior
minimum.
"""
function bfgs_hessian(history, x, lower, upper, parameters)
    matrices = history.hess
    if isempty(matrices) || !(last(matrices) isa AbstractMatrix)
        throw(
            ArgumentError(
                "No final BFGS matrix: run box_bfgs with limited_memory = false and output_hessian = true. " *
                    "A scalar final matrix means no updates since the last reset.",
            )
        )
    end
    last_reset = findlast(matrix -> !(matrix isa AbstractMatrix), matrices)
    if isnothing(last_reset)
        last_reset = 1
    end
    updates = count(k -> matrices[k] != matrices[k - 1], (last_reset + 1):length(matrices))

    inverse = Matrix{Float64}(last(matrices))
    unit_hessian = Matrix(LinearAlgebra.inv(LinearAlgebra.Symmetric((inverse + inverse') / 2)))
    q = [log10(unscale_sequential_parameter(parameter, xi)) for (parameter, xi) in zip(parameters, x)]
    # u = (x - lower) / (upper - lower), so du/dq = (dx/dq) / (upper - lower).
    dudq = [optimization_coordinate_derivative(parameter, qi) for (parameter, qi) in zip(parameters, q)] ./ (upper .- lower)
    hessian = unit_hessian .* (dudq * dudq')
    hessian = (hessian + hessian') / 2
    names = [parameter.shortname for parameter in parameters]
    return (; names, hessian, q, updates)
end

function bfgs_hessian(vc::VoltageCalibration)
    if ismissing(vc.history) || ismissing(vc.calibrated_cell_parameters)
        throw(ArgumentError("Solve the calibration first, with solve(vc; limited_memory = false, output_hessian = true)."))
    end
    sim = deepcopy(vc.sim)
    _, x_setup = vectorize_cell_parameters_for_calibration(vc, sim)
    if !all(==(1), diff(x_setup.offsets))
        throw(ArgumentError("Only scalar free parameters are supported."))
    end
    # The free parameters in the order of the optimization variables of solve(vc)
    paths = x_setup.names
    x = Float64[get_nested_json_value(vc.calibrated_cell_parameters, path) for path in paths]
    lower = Float64[vc.parameter_targets[path].vmin for path in paths]
    upper = Float64[vc.parameter_targets[path].vmax for path in paths]
    parameters = [
        SequentialCalibrationParameter(join(path, "."), [path], lb, ub, :linear) for (path, lb, ub) in zip(paths, lower, upper)
    ]
    return bfgs_hessian(vc.history, x, lower, upper, parameters)
end

"""
    compare_hessians(hessian, other; label = "BFGS")

Compare another Hessian with the finite-difference Hessians of `evaluate_calibration_hessian`, at each of their
steps, as `compareHessians` of the MATLAB scripts of Schmitt et al. (2026): the relative difference
‖H - H_FD‖/‖H_FD‖ (Frobenius), the largest difference of an entry, and the eigenvalues side by side, over the
parameters that are not at a bound. `other` needs the fields `names` and `hessian`, in log10 coordinates, such as
the results of `bfgs_hessian` and `evaluate_output_sensitivities`; its parameters are matched by name.

Prints the comparison and returns `names`, `steps`, `relative_difference`, `largest_difference`, `eigenvalues`
(one column per step) and `other_eigenvalues`.
"""
function compare_hessians(hessian, other; label = "BFGS")
    free = .!hessian.at_bound
    names = hessian.names[free]
    matches = [findfirst(==(name), other.names) for name in names]
    if any(isnothing, matches)
        throw(ArgumentError("The Hessians have different parameters: $(hessian.names) and $(other.names)."))
    end
    permutation = Int.(matches)
    H_other = other.hessian[permutation, permutation]
    H_other = (H_other + H_other') / 2
    nsteps = length(hessian.steps)
    relative_difference = zeros(nsteps)
    largest_difference = zeros(nsteps)
    eigenvalues = zeros(length(names), nsteps)
    for k in 1:nsteps
        H = hessian.hessians[free, free, k]
        relative_difference[k] = LinearAlgebra.norm(H_other - H) / max(LinearAlgebra.norm(H), eps())
        largest_difference[k] = maximum(abs.(H_other - H))
        eigenvalues[:, k] = LinearAlgebra.eigvals(LinearAlgebra.Symmetric(H))
    end
    other_eigenvalues = LinearAlgebra.eigvals(LinearAlgebra.Symmetric(H_other))

    fmt = format_identifiability_number
    if any(hessian.at_bound)
        println("Left out, at a bound: $(join(hessian.names[hessian.at_bound], ", ")).")
    end
    table = Matrix{Any}(undef, nsteps, 3)
    for k in 1:nsteps
        table[k, :] = [fmt(hessian.steps[k]), fmt(relative_difference[k]), fmt(largest_difference[k])]
    end
    print_identifiability_table(table, ["FD step", "Relative difference", "Largest difference"], "$label and finite-difference Hessians")
    header = vcat(["Mode", label], ["FD, step $(fmt(h))" for h in hessian.steps])
    table = Matrix{Any}(undef, length(names), nsteps + 2)
    for m in eachindex(names)
        table[m, :] = vcat(["$m", fmt(other_eigenvalues[m])], [fmt(eigenvalues[m, k]) for k in 1:nsteps])
    end
    print_identifiability_table(table, header, "Eigenvalues, ascending")
    return (; names, steps = hessian.steps, relative_difference, largest_difference, eigenvalues, other_eigenvalues, label)
end
