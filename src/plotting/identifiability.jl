export plot_hessian_eigenvectors, plot_output_sensitivities

"""
    plot_hessian_eigenvectors(report; new_window = true, title = "Eigenvectors of the Hessian")

Heatmap of the eigenvectors of the Hessian in an `identifiability_report`, as Figure 16 of Schmitt et al.
(2026): one column per eigenvector, in ascending order of eigenvalue, with the components written in the
cells and the eigenvalue and half-width in decades of each eigenvector under it. A column with a small
eigenvalue is a combination of parameters that the data determine poorly. Requires a Makie backend.
"""
function plot_hessian_eigenvectors(arg...; kwarg...)
    check_plotting_availability()
    return plot_hessian_eigenvectors_impl(arg...; kwarg...)
end

function plot_hessian_eigenvectors_impl end

"""
    plot_output_sensitivities(sensitivities; new_window = true)

The observed and simulated voltage, and below them the sensitivity of the voltage to log10 of each parameter
over time, from `evaluate_output_sensitivities`. Parameters whose curves have the same shape act on the voltage
in the same way and are hard to tell apart. Requires a Makie backend.
"""
function plot_output_sensitivities(arg...; kwarg...)
    check_plotting_availability()
    return plot_output_sensitivities_impl(arg...; kwarg...)
end

function plot_output_sensitivities_impl end
