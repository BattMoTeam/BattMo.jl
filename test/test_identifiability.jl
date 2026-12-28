using BattMo, Test, Jutul
using LinearAlgebra: dot, diag, inv, issymmetric

@testset "Finite-difference Hessian of a quadratic" begin
    A = [4.0 1.0 0.5; 1.0 3.0 0.2; 0.5 0.2 2.0]
    b = [0.1, -0.2, 0.3]
    objective_gradient(x) = (dot(x, A * x) / 2 + dot(b, x), A * x + b)
    lower = zeros(3)
    upper = ones(3)

    # Central differences inside the box, the mirrored one-sided stencil at the upper bound. All are exact for a
    # quadratic, up to round-off.
    x = [0.2, 0.5, 1.0]
    result = finite_difference_hessian(objective_gradient, x, lower, upper; steps = [1.0e-2, 1.0e-4])
    @test result.schemes == [:central :central; :central :central; :backward :backward]
    for k in 1:2
        @test isapprox(result.hessians[:, :, k], A; rtol = 1.0e-8)
        @test issymmetric(result.hessians[:, :, k])
    end
    @test all(result.asymmetry .< 1.0e-8)
    @test isnan(result.step_change[1]) && result.step_change[2] < 1.0e-8
    @test result.evaluations == 1 + 2 * 3 * 2
    @test result.value ≈ first(objective_gradient(x))
    @test result.gradient ≈ last(objective_gradient(x))

    at_lower = finite_difference_hessian(objective_gradient, [0.0, 0.5, 0.5], lower, upper; steps = [1.0e-3])
    @test at_lower.schemes[:, 1] == [:forward, :central, :central]
    @test isapprox(at_lower.hessians[:, :, 1], A; rtol = 1.0e-8)

    @test_throws ArgumentError finite_difference_hessian(objective_gradient, x, lower, upper; steps = [0.6])
    @test_throws ArgumentError finite_difference_hessian(objective_gradient, x, lower, upper; steps = Float64[])
    @test_throws ArgumentError finite_difference_hessian(objective_gradient, [1.5, 0.5, 0.5], lower, upper; steps = [1.0e-3])
end

@testset "Identifiability report of a known Hessian" begin
    H = [2.0 1.0; 1.0 2.0]
    hessian = (;
        names = ["a", "b"],
        values = [1.0, 10.0],
        q = [0.0, 1.0],
        lower = [-1.0, 0.0],
        upper = [1.0, 2.0],
        at_bound = [false, false],
        value = 4.0e-6,
        gradient = [0.0, 0.0],
        steps = [1.0e-3],
        hessians = reshape(H, 2, 2, 1),
    )
    report = identifiability_report(hessian; rmse_increase = 1.0e-3)
    # RMSE 2 mV, so an increase of 1 mV is an objective increase of (3 mV)² - (2 mV)².
    increase = 9.0e-6 - 4.0e-6
    @test report.rmse ≈ 2.0e-3
    @test report.objective_increase ≈ increase
    @test report.eigenvalues ≈ [1.0, 3.0]
    @test report.condition_number ≈ 3.0
    @test report.mode_halfwidth ≈ sqrt.(2 * increase ./ [1.0, 3.0])
    @test report.conditional_halfwidth ≈ sqrt.(2 * increase ./ [2.0, 2.0])
    @test report.profile_halfwidth ≈ sqrt.(2 * increase .* diag(inv(H)))
    @test report.compensation ≈ sqrt.(diag(H) .* diag(inv(H)))
    @test report.correlation ≈ [1.0 -0.5; -0.5 1.0]
    @test report.newton_step ≈ [0.0, 0.0]
    for m in 1:2
        vector = report.eigenvectors[:, m]
        @test vector[argmax(abs.(vector))] > 0
        @test H * vector ≈ report.eigenvalues[m] * vector
    end

    # The predicted decrease of the Newton step: ½ gᵀH⁻¹g
    gradient = [1.0e-6, -2.0e-6]
    with_gradient = identifiability_report(merge(hessian, (; gradient)); rmse_increase = 1.0e-3)
    @test with_gradient.newton_step ≈ -(inv(H) * gradient)
    @test with_gradient.predicted_decrease ≈ dot(gradient, inv(H) * gradient) / 2

    # A parameter at a bound is left out.
    at_bound = identifiability_report(merge(hessian, (; at_bound = [false, true])); rmse_increase = 1.0e-3)
    @test at_bound.names == ["a"]
    @test at_bound.bound_names == ["b"]
    @test at_bound.eigenvalues ≈ [2.0]
    @test_throws ArgumentError identifiability_report(merge(hessian, (; at_bound = [true, true])))

    # Without positive curvature, the width along that direction and the refitted widths are not defined.
    indefinite = identifiability_report(merge(hessian, (; hessians = reshape([1.0 2.0; 2.0 1.0], 2, 2, 1))))
    @test indefinite.eigenvalues ≈ [-1.0, 3.0]
    @test isinf(indefinite.mode_halfwidth[1]) && isfinite(indefinite.mode_halfwidth[2])
    @test all(isinf, indefinite.profile_halfwidth)
    @test all(isnan, indefinite.correlation)
    @test isnan(indefinite.predicted_decrease)
    @test isinf(indefinite.condition_number)

    # Several steps need a choice.
    two_steps = merge(hessian, (; steps = [1.0e-2, 1.0e-3], hessians = cat(2H, H; dims = 3)))
    @test_throws ArgumentError identifiability_report(two_steps)
    @test identifiability_report(two_steps; step = 1.0e-3).eigenvalues ≈ [1.0, 3.0]
    @test_throws ArgumentError identifiability_report(two_steps; step = 1.0e-4)
    @test_throws ArgumentError identifiability_report(hessian; rmse_increase = 0.0)
end

@testset "BFGS Hessian in log10 coordinates" begin
    # A log-scaled and a linear parameter, with optimization variables x = (log10(p₁), p₂)
    parameters = [
        SequentialCalibrationParameter("log_parameter", [["a"]], 1.0e-12, 1.0e-8, :log),
        SequentialCalibrationParameter("linear_parameter", [["b"]], 0.5, 4.5, :linear),
    ]
    lower = [-12.0, 0.5]
    upper = [-8.0, 4.5]
    x = [-10.0, 2.0]
    H_x = [3.0 0.4; 0.4 1.5]
    # In the unit box u = (x - lower) / (upper - lower), the Hessian is W H_x W with W the box widths.
    widths = upper .- lower
    H_u = H_x .* (widths * widths')
    history = (; hess = (0.1, inv(H_u) .+ 1.0e-3, inv(H_u)))
    approximation = bfgs_hessian(history, x, lower, upper, parameters)
    # dx/dq is 1 for log10(p₁) and p₂ ln(10) for p₂.
    dxdq = [1.0, 2.0 * log(10.0)]
    @test approximation.hessian ≈ H_x .* (dxdq * dxdq')
    @test approximation.names == ["log_parameter", "linear_parameter"]
    @test approximation.q ≈ [-10.0, log10(2.0)]
    @test approximation.updates == 2

    @test_throws ArgumentError bfgs_hessian((; hess = (0.1, 1.0)), x, lower, upper, parameters)
    @test_throws ArgumentError bfgs_hessian((; hess = ()), x, lower, upper, parameters)

    # The full matrix of a run of Jutul's optimizer on a quadratic
    quadratic(x) = (dot(x .- 0.3, H_x * (x .- 0.3)) / 2, H_x * (x .- 0.3))
    _, x_opt, run = Jutul.LBFGS.box_bfgs([0.9, 0.9], quadratic, [0.0, 0.0], [1.0, 1.0]; limited_memory = false, output_hessian = true, print = 0, max_it = 50)
    log_parameters = [SequentialCalibrationParameter(name, [[name]], 1.0, 10.0, :log) for name in ("c", "d")]
    run_approximation = bfgs_hessian(run, x_opt, [0.0, 0.0], [1.0, 1.0], log_parameters)
    @test run_approximation.updates >= 1
    @test issymmetric(run_approximation.hessian)
end

@testset "Identifiability of a simulated discharge" begin
    cell_parameters = load_cell_parameters(; from_default_set = "xu_2015")
    cycling_protocol = load_cycling_protocol(; from_default_set = "cc_discharge")
    cycling_protocol["InitialStateOfCharge"] = 0.8
    cycling_protocol["LowerVoltageLimit"] = 2.0
    cycling_protocol["DRate"] = 0.5
    model_setup = LithiumIonBattery()
    time_steps = fill(50.0, 10)
    sim = Simulation(model_setup, cell_parameters, cycling_protocol; time_steps)
    output = solve(sim; info_level = -1)
    t = output.time_series["Time"]
    V = output.time_series["Voltage"]

    # The reaction rate constant and the volumetric surface area of the positive electrode enter the model only
    # as their product, so in log10 coordinates the Hessian is singular along (1, -1)/√2.
    catalog = sequential_parameter_catalog(["pe_j0", "pe_vsa"])
    hessian = evaluate_calibration_hessian(sim, t, V; catalog, steps = [1.0e-2, 1.0e-3])
    @test hessian.names == ["pe_j0", "pe_vsa"]
    @test hessian.value < 1.0e-12
    @test !any(hessian.at_bound)
    @test hessian.schemes == fill(:central, 2, 2)
    report = identifiability_report(hessian; step = 1.0e-3)
    @test abs(report.eigenvalues[1]) < 1.0e-4 * report.eigenvalues[2]
    @test isapprox(abs.(report.eigenvectors[:, 1]), fill(1 / sqrt(2), 2); atol = 1.0e-3)
    @test report.eigenvectors[1, 1] * report.eigenvectors[2, 1] < 0
    print_identifiability_report(report)

    # The data are the model's own output: the residual vanishes, so the Gauss-Newton Hessian equals the full one.
    sensitivities = evaluate_output_sensitivities(sim, t, V; catalog, step = 1.0e-3)
    @test sensitivities.value < 1.0e-12
    @test sum(sensitivities.weight) ≈ 1.0
    @test isapprox(sensitivities.sensitivities[:, 1], sensitivities.sensitivities[:, 2]; rtol = 1.0e-3)
    @test isapprox(sensitivities.hessian, hessian.hessians[:, :, 2]; rtol = 1.0e-3)
    comparison = compare_hessians(hessian, sensitivities; label = "Gauss-Newton")
    @test all(comparison.relative_difference .< 1.0e-2)

    # With a misfit, the adjoint gradient and the objective of the sensitivities agree with finite differences.
    shifted_voltage = V .+ 5.0e-3
    catalog = sequential_parameter_catalog(["pe_D", "elyte_bg"])
    check = check_calibration_gradient(sim, t, shifted_voltage; catalog, steps = [1.0e-2, 1.0e-3])
    @test all(check.relative_error[:, 2] .< 1.0e-3)
    shifted_sensitivities = evaluate_output_sensitivities(sim, t, shifted_voltage; catalog, step = 1.0e-3)
    @test shifted_sensitivities.value ≈ check.value rtol = 1.0e-8
    @test isapprox(shifted_sensitivities.gradient, check.adjoint; rtol = 1.0e-3)

    # The free parameters of a VoltageCalibration give the same Hessian as the catalog.
    vc = VoltageCalibration(t, shifted_voltage, sim)
    free_calibration_parameter!(vc, ["PositiveElectrode", "ActiveMaterial", "DiffusionCoefficient"]; lower_bound = 1.0e-16, upper_bound = 1.0e-12)
    free_calibration_parameter!(vc, ["Electrolyte", "BruggemanCoefficient"]; lower_bound = 0.5, upper_bound = 4.0)
    vc_hessian = evaluate_calibration_hessian(vc; steps = [1.0e-3])
    catalog_hessian = evaluate_calibration_hessian(sim, t, shifted_voltage; catalog, steps = [1.0e-3])
    @test vc_hessian.names == ["Electrolyte.BruggemanCoefficient", "PositiveElectrode.ActiveMaterial.DiffusionCoefficient"]
    @test catalog_hessian.names == ["elyte_bg", "pe_D"]
    @test vc_hessian.hessians ≈ catalog_hessian.hessians rtol = 1.0e-8

    # The full BFGS matrix of the last group, compared with the finite-difference Hessian at its result
    result = calibrate_sequential_group(sim, t, shifted_voltage; catalog, maxit = 4, print = 0, full_bfgs = true)
    @test size(result.bfgs_hessian.hessian) == (2, 2)
    @test result.bfgs_hessian.names == ["elyte_bg", "pe_D"]
    fitted = Simulation(model_setup, result.cell_parameters, cycling_protocol; time_steps)
    fitted_hessian = evaluate_calibration_hessian(fitted, t, shifted_voltage; catalog, steps = [1.0e-3])
    bfgs_comparison = compare_hessians(fitted_hessian, result.bfgs_hessian)
    @test length(bfgs_comparison.relative_difference) == 1
    @test isnothing(calibrate_sequential_group(sim, t, shifted_voltage; catalog, maxit = 1, print = 0).bfgs_hessian)

    # The relative sensitivities do not depend on the scaling of a parameter.
    sensitivity = evaluate_sequential_sensitivities(sim, t, shifted_voltage; catalog)
    linear_catalog = deepcopy(catalog)
    linear_catalog["pe_D"].scaling = :linear
    linear_sensitivity = evaluate_sequential_sensitivities(sim, t, shifted_voltage; catalog = linear_catalog)
    @test sensitivity.relative_gradient ≈ linear_sensitivity.relative_gradient rtol = 1.0e-6
    @test sensitivity.relative_gradient ≈ check.adjoint ./ log(10.0) rtol = 1.0e-8
end
