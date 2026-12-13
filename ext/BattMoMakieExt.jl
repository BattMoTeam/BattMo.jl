module BattMoMakieExt

using BattMo, RuntimeGeneratedFunctions
using Statistics: mean
using Makie: Makie
using Makie: Slider, Label, Axis, Colorbar, Figure, Observable, GridLayout, Legend
using Makie: scatterlines!, contourf!, vlines!, lines!, autolimits!, band!
using Makie: on, axislegend
using Jutul: si_unit, plot_primitives, physical_representation

RuntimeGeneratedFunctions.init(@__MODULE__)

@inline function _sci_tick(v::Real; digits::Int = 1)
    if v == 0
        return "0"
    end
    e = floor(Int, log10(abs(v)))
    m = v / (10.0^e)
    mr = round(m; digits = digits)
    return string(mr, "e", e)
end

function BattMo.check_plotting_availability_impl()
    return true
end

function BattMo.independent_figure(fig)
    backend_str = string(nameof(Makie.current_backend()))
    return if backend_str == "GLMakie"
        BattMo.independent_figure_GLMakie(fig)
    elseif backend_str == "WGLMakie"
        BattMo.independent_figure_WGLMakie(fig)

    else
        @warn "Independent figure creation not implemented for backend $(Makie.current_backend())."
    end
end

function BattMo.plot_cell_curves_impl(cell_parameters::CellParameters; new_window = true)
    num_points = 100

    function last_key(path::String)
        parts = split(path, '/')
        return parts[end]
    end

    meta_data = get_cell_parameters_meta_data()

    # --- Define the known functional parameters ---
    param_map = Dict(
        "NegativeElectrode/ActiveMaterial/OpenCircuitPotential" => (BattMo.setup_ocp_evaluation_expression_from_string, [:c, :T, :refT, :cmax]),
        "PositiveElectrode/ActiveMaterial/OpenCircuitPotential" => (BattMo.setup_ocp_evaluation_expression_from_string, [:c, :T, :refT, :cmax]),
        "NegativeElectrode/ActiveMaterial/DiffusionCoefficient" => (BattMo.setup_electrode_diff_evaluation_expression_from_string, [:c, :T, :refT, :cmax]),
        "PositiveElectrode/ActiveMaterial/DiffusionCoefficient" => (BattMo.setup_electrode_diff_evaluation_expression_from_string, [:c, :T, :refT, :cmax]),
        "NegativeElectrode/ActiveMaterial/ReactionRateConstant" => (BattMo.setup_reaction_rate_constant_evaluation_expression_from_string, [:c, :T]),
        "PositiveElectrode/ActiveMaterial/ReactionRateConstant" => (BattMo.setup_reaction_rate_constant_evaluation_expression_from_string, [:c, :T]),
        "Electrolyte/IonicConductivity" => (BattMo.setup_conductivity_evaluation_expression_from_string, [:c, :T]),
        "Electrolyte/DiffusionCoefficient" => (BattMo.setup_diffusivity_evaluation_expression_from_string, [:c, :T]),
    )

    # --- collect only the parameters that exist and are plottable ---
    functional_params = String[]
    for (param_path, _) in param_map
        keys = split(param_path, "/")
        val = cell_parameters.all
        for k in keys
            if isa(val[k], Real)
                val = nothing
                break
            end
            val = val[k]
        end
        if !(val === nothing)
            push!(functional_params, param_path)
        end
    end

    n = length(functional_params)
    ncols = ceil(Int, sqrt(n))
    nrows = ceil(Int, n / ncols)

    # --- auto-scale figure size based on rows/cols ---
    fig = Figure(size = (400 * ncols, 300 * nrows))

    for (i, param_path) in enumerate(functional_params)
        # Retrieve value from nested Dict
        keys = split(param_path, "/")
        val = cell_parameters.all
        for k in keys
            val = val[k]
        end

        # Determine axis label and concentration range
        if occursin("NegativeElectrode", param_path)
            cmax = cell_parameters.all["NegativeElectrode"]["ActiveMaterial"]["MaximumConcentration"]
            c_range = range(0, cmax, length = num_points)
            x_values = c_range ./ cmax
            x_label = "Stoichiometry  /  -"
        elseif occursin("PositiveElectrode", param_path)
            cmax = cell_parameters.all["PositiveElectrode"]["ActiveMaterial"]["MaximumConcentration"]
            c_range = range(0, cmax, length = num_points)
            x_values = c_range ./ cmax
            x_label = "Stoichiometry  /  -"
        elseif occursin("Electrolyte", param_path)
            c0 = cell_parameters.all["Electrolyte"]["Concentration"]
            c_range = range(0.2c0, 4c0, length = num_points)
            x_values = c_range
            unit = meta_data["Concentration"]["unit"]
            x_label = "Electrolyte concentration  /  $unit"
            cmax = missing
        else
            c_range = range(0, 1, length = num_points)
            x_values = c_range
            x_label = "c"
            cmax = missing
        end

        # --- row-wise placement ---
        row = (i - 1) ÷ ncols
        col = (i - 1) % ncols

        y = Float64[]
        refT_val = get(cell_parameters.all["Cell"], "ReferenceTemperature", BattMo.DEFAULT_REFERENCE_TEMPERATURE)
        T_val = refT_val

        if isa(val, AbstractString) && haskey(param_map, param_path)
            quantity = last_key(param_path)
            unit = meta_data[quantity]["unit"]
            ax = Axis(
                fig[row, col], title = param_path,
                xlabel = x_label, ylabel = "$quantity / $unit",
            )
            setup_func, args_symbols = param_map[param_path]
            f_expr = setup_func(val)
            f_generated = @RuntimeGeneratedFunction(f_expr)

            # Evaluate function with the appropriate arguments
            if :cmax in args_symbols && :refT in args_symbols
                y = [f_generated(c, T_val, refT_val, cmax) for c in c_range]
            elseif length(args_symbols) == 2
                y = [f_generated(c, T_val) for c in c_range]
            else
                y = [f_generated(c) for c in c_range]
            end
            lines!(ax, x_values, y, color = :blue)

        elseif isa(val, Dict)
            quantity = last_key(param_path)
            unit = meta_data[quantity]["unit"]
            ax = Axis(
                fig[row, col], title = param_path,
                xlabel = x_label, ylabel = "$quantity / $unit",
            )

            if all(haskey(val, k) for k in ["X", "Y"])
                x_values, y = val["X"], val["Y"]
            elseif haskey(val, "FunctionName")
                f = BattMo.setup_function_from_function_name(val["FunctionName"])
                if isa(cmax, Missing)
                    y = [f(c, T_val) for c in c_range]
                else
                    try
                        y = [f(c, T_val, T_val, cmax) for c in c_range]
                    catch
                        y = [f(c, T_val) for c in c_range]
                    end
                end
            end
            lines!(ax, x_values, y, color = :blue)
        end
    end

    if new_window
        BattMo.independent_figure(fig)
    end
    return fig
end


function BattMo.plot_output_impl(
        output::SimulationOutput,
        variables::Union{Vector{String}, Vector{Any}, Vector{Any}};
        layout::Union{Nothing, Tuple{Int, Int}} = nothing,
        new_window = true,
    )
    grouped_vars = [isa(g, String) ? [g] : g for g in variables]
    nplots = length(grouped_vars)

    # Determine layout
    if layout === nothing
        nrows = floor(Int, sqrt(nplots))
        ncols = ceil(Int, nplots / nrows)
    else
        nrows, ncols = layout
        if nrows * ncols < nplots
            error("Layout $(nrows)x$(ncols) is too small for $nplots plots.")
        end
    end

    fig = Figure(size = (1000, 350 * nrows))
    grid = fig[1, 1] = GridLayout()

    # Get time info
    time_series_data = output.time_series
    full_time = time_series_data["Time"]
    nt = length(full_time)
    available_time_vars = keys(time_series_data)

    # Get metadata for units
    meta_data = BattMo.get_output_variables_meta_data()

    function canonical_output_variable_name(name::AbstractString)
        aliases = Dict(
            "SEIThickness" => "NegativeElectrodeInterphaseThickness",
            "NormalizedSEIThickness" => "NegativeElectrodeInterphaseNormalizedThickness",
            "SEIVoltageDrop" => "NegativeElectrodeInterphaseVoltageDrop",
            "NormalizedSEIVoltageDrop" => "NegativeElectrodeInterphaseNormalizedVoltageDrop",
        )
        return get(aliases, name, name)
    end

    function flatten_states_for_plotting(states_data)
        flat = Dict{String, Any}()
        for (name, info) in meta_data
            if get(info, "case", nothing) != "states"
                continue
            end
            try
                canonical_name = canonical_output_variable_name(name)
                if !haskey(flat, canonical_name)
                    flat[canonical_name] = BattMo.get_nested_output_value(states_data, BattMo.output_state_path(canonical_name), canonical_name)
                end
            catch
            end
        end
        return flat
    end
    flat_states_data = flatten_states_for_plotting(output.states)

    function resolve_output_variable_name(data::AbstractDict, name::AbstractString)
        canonical_name = canonical_output_variable_name(name)
        if haskey(data, canonical_name)
            return canonical_name
        end
        return String(name)
    end

    # Helper: Parse variable string
    function parse_variable(varstr::String)
        base = match(r"(.+)vs", varstr) |> x -> strip(x[1])

        dims = occursin(r"vs", varstr) ? match(r"vs (.+?)(?: at|$)", varstr) |> x -> split(strip(x[1]), r" and ") : []

        selectors = Dict{String, Union{Nothing, Int, Symbol}}()
        for cap in eachmatch(r"(\w+) index (\w+)", varstr)
            dim = String(cap[1])
            idx = if cap[2] == "end"
                :end
            else
                parse(Int, cap[2])
            end
            selectors[dim] = idx
        end
        return (base = strip(base), dims = dims, selectors = selectors)
    end

    # Helper: Get unit string for main quantities only (with slash and spaces)
    function get_main_unit_str(quantity)
        if haskey(meta_data, quantity) && haskey(meta_data[quantity], "unit")
            unit = meta_data[quantity]["unit"]
            return isempty(unit) ? "" : "  / $unit"   # two spaces, slash, space, then unit
        end
        return ""
    end

    # Helper: Build title suffix with actual index values and units for dims if available (no slash, just space before unit)
    function build_title_suffix(non_plot_dims, sel, known_dims)
        parts = String[]
        for d in non_plot_dims
            idx = get(sel, d, nothing)
            if idx === :end
                idx = length(known_dims[d])
            elseif idx === nothing
                push!(parts, "$(d)=all")
                continue
            end
            val = known_dims[d][idx]

            # Determine unit string for dimension
            unit_str = ""
            if d == "Position" || d == "NegativeElectrodeActiveMaterialRadius" || d == "PositiveElectrodeActiveMaterialRadius"
                val = val * 1.0e6   # convert from meters to μm
                unit_str = " μm"
            elseif d == :Time
                if haskey(meta_data, "Time") && haskey(meta_data["Time"], "unit")
                    u = meta_data["Time"]["unit"]
                    if !isempty(u)
                        unit_str = " $u"
                    end
                end
            else
                if haskey(meta_data, string(d)) && haskey(meta_data[string(d)], "unit")
                    u = meta_data[string(d)]["unit"]
                    if !isempty(u)
                        unit_str = " $u"
                    end
                end
            end

            val_str = isa(val, Number) ? string(round(val, digits = 3)) : string(val)
            push!(parts, "$(d)=$val_str$unit_str")
        end

        return isempty(parts) ? "" : " at " * join(parts, ", ")
    end

    # Helper: Warn and skip if all data are NaNs
    function all_nan_warn(varstr, data)
        if all(isnan, data)
            @warn "All values are NaN for variable \"$varstr\". Data will not be visible in the plot."
            return true
        end
        return false
    end

    # Main loop
    for (i, var_group) in enumerate(grouped_vars)
        row = div(i - 1, ncols) + 1
        col = mod(i - 1, ncols) + 1
        subgrid = GridLayout()
        grid[row, col] = subgrid

        ax_432 = Axis(subgrid[1, 1])
        plotted_lines = false
        plot_type = nothing  # :line or :contour or nothing

        for varstr in var_group
            try
                parsed = parse_variable(varstr)
                dims = parsed.dims
                dims = String.(dims)
                sel = parsed.selectors

                # State variables and metrics
                states_data = flat_states_data
                metric_data = output.metrics
                time_series = output.time_series

                data = merge(states_data, metric_data, time_series)
                clean_var = resolve_output_variable_name(data, parsed.base)
                main_unit_str = get_main_unit_str(clean_var)

                var_data = data[clean_var]

                rad_pe = data["PositiveElectrodeActiveMaterialRadius"] * 1.0e6
                rad_ne = data["NegativeElectrodeActiveMaterialRadius"] * 1.0e6
                pos = data["Position"] * 1.0e6
                nt = length(full_time)
                cycles = metric_data["CycleIndex"]

                known_dims = Dict(pairs(data))
                dim_lengths = Dict("Time" => nt, "Position" => length(pos), "NegativeElectrodeActiveMaterialRadius" => length(rad_ne), "PositiveElectrodeActiveMaterialRadius" => length(rad_pe), "CycleNumber" => length(cycles))
                sz = size(var_data)

                # Ensure dims are plain strings
                dims = String.(dims)

                # Build dimension assignments
                dim_assignments = Dict{Int, String}()
                for (i, s) in enumerate(sz)
                    assigned = false

                    # Only look at dims specified in the "vs"
                    for d in dims
                        if haskey(data, d) && length(data[d]) == s
                            dim_assignments[i] = d
                            assigned = true
                            break
                        end
                    end

                    # Also check selectors
                    if !assigned
                        for d in keys(sel)
                            if haskey(data, d) && length(data[d]) == s
                                dim_assignments[i] = d
                                assigned = true
                                break
                            end
                        end
                    end

                    if !assigned
                        error("Could not assign dimension $i for variable $clean_var with size $sz (length: $s)")
                    end
                end

                # Now plot_dims_syms is exactly the dims from "vs"
                plot_dims_syms = dims
                non_plot_dims = setdiff(collect(values(dim_assignments)), plot_dims_syms)

                # Build slicing tuple
                slices = Any[]
                for i in 1:ndims(var_data)
                    dim_sym = dim_assignments[i]
                    if dim_sym in plot_dims_syms
                        push!(slices, Colon())
                    elseif haskey(sel, dim_sym)
                        idx = get(sel, dim_sym, nothing)
                        if idx === :end
                            push!(slices, length(data[dim_sym]))
                        elseif idx isa Int
                            push!(slices, idx)
                        else
                            error("Selector index has wrong type for non-plotted dimension $dim_sym in \"$varstr\"")
                        end
                    end
                end


                # Extract data slice
                data_slice = var_data[slices...]

                # Check for all NaN slice and skip if so
                if all_nan_warn(varstr, vec(data_slice))
                    continue
                end

                # Build axis values
                x_sym = plot_dims_syms[1]
                x_vals = known_dims[x_sym]
                x_label = string(x_sym) * "  /  " * meta_data[String(x_sym)]["unit"]

                if length(plot_dims_syms) == 1
                    title_suffix = build_title_suffix(non_plot_dims, sel, known_dims)
                    label_with_suffix = isempty(title_suffix) ? varstr : "$title_suffix"

                    lines!(ax_432, x_vals, vec(data_slice), label = label_with_suffix)
                    ax_432.xlabel = x_label
                    ax_432.ylabel = clean_var * main_unit_str
                    # Set the title explicitly using title! function:
                    ax_432.title = isempty(title_suffix) ? varstr : "$clean_var"
                    plotted_lines = true
                    plot_type = :line

                elseif length(plot_dims_syms) == 2
                    if plot_type == :line
                        @warn "Mixing line and contour plots in the same subplot is not supported."
                    end
                    plot_type = :contour

                    y_sym = plot_dims_syms[2]
                    y_vals = known_dims[y_sym]
                    y_label = string(y_sym) * "  /  " * meta_data[String(x_sym)]["unit"]

                    if size(data_slice) == (length(y_vals), length(x_vals))
                        z = data_slice
                    elseif size(data_slice) == (length(x_vals), length(y_vals))
                        z = data_slice'
                    else
                        error("Unexpected shape $(size(data_slice)), expected (y,x)=($(length(y_vals)),$(length(x_vals)))")
                    end

                    co = contourf!(ax_432, x_vals, y_vals, z'; colormap = :viridis)

                    ax_432.xlabel = x_label
                    ax_432.ylabel = y_label
                    Colorbar(subgrid[1, 2], co, label = "$main_unit_str")

                    title_suffix = build_title_suffix(non_plot_dims, sel, known_dims)
                    ax_432.title = isempty(title_suffix) ? varstr : "$clean_var$title_suffix"

                else
                    error("More than 2 plot dimensions not supported: $dims")
                end

            catch e
                error("Failed to plot \"$varstr\": $(sprint(showerror, e))")
            end
        end

        if plotted_lines
            axislegend(ax_432)
            # Clear title if multiple lines to avoid clutter, or you can customize
            if var_group isa Vector && length(var_group) > 1
                ax_432.title = ""
            end
        end
    end

    if new_window

        BattMo.independent_figure(fig)
    end
    return fig
end


function BattMo.plot_dashboard_impl(output; plot_type = "simple", new_window = true, titlestr = "")

    time_series = output.time_series
    t = time_series["Time"] / si_unit("hour")
    I = time_series["Current"]
    E = time_series["Voltage"]

    if plot_type == "simple"
        fig = Figure(size = (1200, 1000))
        grid = fig[1, 1] = GridLayout()

        if isempty(titlestr)
            titlestr = "Simple Dashboard"
        end
        Label(grid[0, 1:3], titlestr, fontsize = 24, halign = :center)

        ax_current = Axis(grid[1, 1:3], title = "Current  /  A")
        ax_current.xlabel = "Time  /  h"
        scatterlines!(ax_current, t, I; linewidth = 4, markersize = 10, marker = :cross, markercolor = :black)

        ax_voltage = Axis(grid[2, 1:3], title = "Voltage  /  V")
        ax_voltage.xlabel = "Time  /  h"
        scatterlines!(ax_voltage, t, E; linewidth = 4, markersize = 10, marker = :cross, markercolor = :black)

        if new_window
            BattMo.independent_figure(fig)
        end

        return fig

    elseif plot_type == "line"
        states = output.states

        n_steps = length(t)
        NeAm_pos = states["NegativeElectrode"]["ActiveMaterial"]["Position"]
        PeAm_pos = states["PositiveElectrode"]["ActiveMaterial"]["Position"]
        Elyte_pos = states["Electrolyte"]["Position"]
        NeAm_conc = states["NegativeElectrode"]["ActiveMaterial"]["SurfaceConcentration"]
        PeAm_conc = states["PositiveElectrode"]["ActiveMaterial"]["SurfaceConcentration"]
        Elyte_conc = states["Electrolyte"]["Concentration"]
        NeAm_pot = states["NegativeElectrode"]["ActiveMaterial"]["Potential"]
        PeAm_pot = states["PositiveElectrode"]["ActiveMaterial"]["Potential"]
        Elyte_pot = states["Electrolyte"]["Potential"]

        fig = Figure(size = (1200, 1000))
        grid = fig[1, 1] = GridLayout()

        if isempty(titlestr)
            titlestr = "Line Dashboard"
        end
        Label(grid[0, 1:3], titlestr, fontsize = 24, halign = :center)

        ax_current = Axis(grid[1, 1:3], title = "Current  /  A")
        ax_current.xlabel = "Time  /  h"
        scatterlines!(ax_current, t, I; linewidth = 4, markersize = 10, marker = :cross, markercolor = :black)

        ax_voltage = Axis(grid[2, 1:3], title = "Voltage  /  V")
        ax_voltage.xlabel = "Time  /  h"
        scatterlines!(ax_voltage, t, E; linewidth = 4, markersize = 10, marker = :cross, markercolor = :black)

        slider = Slider(grid[6, 1:3], range = 1:n_steps, startvalue = 1)
        ts = slider.value

        # Time observable for current slider step
        t_line = Observable(t[1])

        # Add vertical dashed grey line to Current and Voltage plots
        vline_current = vlines!(ax_current, t_line, color = :gray, linestyle = :dash)
        vline_voltage = vlines!(ax_voltage, t_line, color = :gray, linestyle = :dash)

        # Update the time for the vertical lines when slider changes
        on(ts) do i
            t_line[] = t[i]
        end

        function state_plot(ax_678, position, data, label)
            x, processed_data, x_label = dashboard_profile(states, position, data)
            obs_data = Observable(processed_data[1, :])
            lines!(ax_678, x, obs_data, label = label; linewidth = 4)
            ax_678.xlabel = x_label
            return on(ts) do i
                obs_data[] = processed_data[i, :]
                autolimits!(ax_678)
            end
        end

        # Concentrations
        state_plot(Axis(grid[3, 1], title = "NeAm Surface Concentration  /  mol·m⁻³"), NeAm_pos, NeAm_conc, "NeAm SurfaceConcentration")
        state_plot(Axis(grid[3, 2], title = "Electrolyte Concentration  /  mol·m⁻³"), Elyte_pos, Elyte_conc, "Elyte C")
        state_plot(Axis(grid[3, 3], title = "PeAm Surface Concentration  /  mol·m⁻³"), PeAm_pos, PeAm_conc, "PeAm SurfaceConcentration")

        # Potentials
        state_plot(Axis(grid[4, 1], title = "NeAm Potential  /  V"), NeAm_pos, NeAm_pot, "NeAm ϕ")
        state_plot(Axis(grid[4, 2], title = "Electrolyte Potential  /  V"), Elyte_pos, Elyte_pot, "Elyte ϕ")
        state_plot(Axis(grid[4, 3], title = "PeAm Potential  /  V"), PeAm_pos, PeAm_pot, "PeAm ϕ")

        if new_window
            BattMo.independent_figure(fig)
        end

        return fig

    elseif plot_type == "contour"
        states = output.states

        NeAm_pos = states["NegativeElectrode"]["ActiveMaterial"]["Position"]
        PeAm_pos = states["PositiveElectrode"]["ActiveMaterial"]["Position"]
        Elyte_pos = states["Electrolyte"]["Position"]
        NeAm_conc = states["NegativeElectrode"]["ActiveMaterial"]["SurfaceConcentration"]
        PeAm_conc = states["PositiveElectrode"]["ActiveMaterial"]["SurfaceConcentration"]
        Elyte_conc = states["Electrolyte"]["Concentration"]
        NeAm_pot = states["NegativeElectrode"]["ActiveMaterial"]["Potential"]
        PeAm_pot = states["PositiveElectrode"]["ActiveMaterial"]["Potential"]
        Elyte_pot = states["Electrolyte"]["Potential"]

        fig = Figure(size = (1200, 1000))
        grid = fig[1, 1] = GridLayout()

        if isempty(titlestr)
            titlestr = "Contour Dashboard"
        end
        Label(grid[0, 1:3], titlestr, fontsize = 24, halign = :center)

        ax_current = Axis(grid[1, 1:3], title = "Current  /  A")
        ax_current.xlabel = "Time  /  h"
        scatterlines!(ax_current, t, I; linewidth = 4, markersize = 10, marker = :cross, markercolor = :black)

        ax_voltage = Axis(grid[2, 1:3], title = "Voltage  /  V")
        ax_voltage.xlabel = "Time  /  h"
        scatterlines!(ax_voltage, t, E; linewidth = 4, markersize = 10, marker = :cross, markercolor = :black)

        function contour_with_labels(parent_grid, row, col, position, data, title)
            subgrid = parent_grid[row, col] = GridLayout()
            x, processed_data, x_label = dashboard_profile(states, position, data)

            ax_678 = Axis(subgrid[1, 1])
            plt = contourf!(ax_678, x, t, processed_data')
            ax_678.ylabel = "Time  /  h"
            ax_678.xlabel = x_label
            ax_678.title = title

            return Colorbar(subgrid[1, 2], plt, width = 15)
        end

        # Concentration plots
        contour_with_labels(grid, 3, 1, NeAm_pos, NeAm_conc, "NeAm Surface Concentration  /  mol·m⁻³")
        contour_with_labels(grid, 3, 2, Elyte_pos, Elyte_conc, "Electrolyte Concentration  /  mol·m⁻³")
        contour_with_labels(grid, 3, 3, PeAm_pos, PeAm_conc, "PeAm Surface Concentration  /  mol·m⁻³")

        # Potential plots
        contour_with_labels(grid, 4, 1, NeAm_pos, NeAm_pot, "NeAm Potential  /  V")
        contour_with_labels(grid, 4, 2, Elyte_pos, Elyte_pot, "Electrolyte Potential  /  V")
        contour_with_labels(grid, 4, 3, PeAm_pos, PeAm_pot, "PeAm Potential  /  V")

        if new_window
            BattMo.independent_figure(fig)
        end

        return fig

    elseif plot_type == "breakdown"
        # Slide-friendly widescreen layout (~1:1.74 height:width ratio)
        fig = Figure(size = (1740, 1000))
        grid = fig[1, 1] = GridLayout()

        title_fs = 34
        label_fs = 30
        tick_fs = 24
        legend_label_fs = 24

        breakdown = BattMo.compute_voltage_breakdown(output)
        t = breakdown["Time"]
        t_h = t ./ 3600
        V = breakdown["Voltage"]
        Vocv = breakdown["OpenCircuitVoltage"]

        ax_voltage = Axis(grid[1, 1], title = "Terminal Voltage and Overvoltage Contributions")
        ax_voltage.xlabel = "Time  /  h"
        ax_voltage.ylabel = "Voltage  /  V"
        ax_voltage.titlesize = title_fs
        ax_voltage.xlabelsize = label_fs
        ax_voltage.ylabelsize = label_fs
        ax_voltage.xticklabelsize = tick_fs
        ax_voltage.yticklabelsize = tick_fs
        lines!(ax_voltage, t_h, V, label = "Voltage", linewidth = 3, color = :black)
        lines!(ax_voltage, t_h, Vocv, label = "OCV", linewidth = 2, color = "#4D4D4D", linestyle = :dash)

        terms = [
            ("Concentration (pos)", breakdown["PositiveSolidConcentrationOverpotential"], "#1F77B4"),
            ("Concentration (neg)", breakdown["NegativeSolidConcentrationOverpotential"], "#17BECF"),
            ("Concentration (elyte)", breakdown["ElectrolyteConcentrationOverpotential"], "#2CA02C"),
            ("Kinetic (pos)", breakdown["PositiveReactionOverpotential"], "#D62728"),
            ("Kinetic (neg)", breakdown["NegativeReactionOverpotential"], "#FF7F0E"),
            ("Ohmic (pos)", breakdown["PositiveSolidPotentialDrop"], "#9467BD"),
            ("Ohmic (neg)", breakdown["NegativeSolidPotentialDrop"], "#8C564B"),
            ("Ohmic (elyte)", breakdown["ElectrolyteOhmicPotentialDrop"], "#7F7F7F"),
        ]

        if haskey(breakdown, "NegativeSEIOverpotential")
            push!(terms, ("SEI (η_SEI)", breakdown["NegativeSEIOverpotential"], "#111111"))
        end

        # Partition the instantaneous voltage gap (OCV - V) by absolute contribution weights.
        # This keeps the stacked top aligned with the OCV curve.
        gap = Vocv .- V
        total_abs = zeros(length(t))
        for (label, values, color) in terms
            total_abs .+= abs.(values)
        end
        cumulative_gap = copy(V)
        for (label, values, color) in terms
            abs_values = abs.(values)
            fraction = zeros(length(t))
            mask = total_abs .> eps()
            fraction[mask] = abs_values[mask] ./ total_abs[mask]
            contrib_gap = gap .* fraction
            next_gap = cumulative_gap .+ contrib_gap
            lower = min.(cumulative_gap, next_gap)
            upper = max.(cumulative_gap, next_gap)
            band!(ax_voltage, t_h, lower, upper; color = (color, 0.45), label = label)
            cumulative_gap = next_gap
        end
        Legend(
            grid[1, 2],
            ax_voltage;
            labelsize = legend_label_fs,
        )

        ax_stack = Axis(grid[2, 1], title = "Overvoltage Contributions (Zoomed Reference)")
        ax_stack.xlabel = "Time  /  h"
        ax_stack.ylabel = "Voltage  /  V"
        ax_stack.titlesize = title_fs
        ax_stack.xlabelsize = label_fs
        ax_stack.ylabelsize = label_fs
        ax_stack.xticklabelsize = tick_fs
        ax_stack.yticklabelsize = tick_fs
        cumulative = zeros(length(t))
        for (label, values, color) in terms
            next_vals = cumulative .+ abs.(values)
            band!(ax_stack, t_h, cumulative, next_vals; color = (color, 0.75), label = label)
            cumulative = next_vals
        end
        Legend(
            grid[2, 2],
            ax_stack;
            labelsize = legend_label_fs,
        )
        Makie.colsize!(grid, 1, Makie.Relative(0.78))
        Makie.colsize!(grid, 2, Makie.Relative(0.22))
        Makie.rowsize!(grid, 1, Makie.Relative(0.58))
        Makie.rowsize!(grid, 2, Makie.Relative(0.42))
        Makie.colgap!(grid, 16)
        Makie.rowgap!(grid, 14)

        if new_window
            BattMo.independent_figure(fig)
        end
        return fig

    else
        error("Unsupported plot_type $plot_type. Use \"simple\", \"line\", \"contour\", or \"breakdown\".")
    end

end

function dashboard_profile(states, position, data)
    if haskey(states, "Cell") && haskey(states["Cell"], "Position")
        cell_position = states["Cell"]["Position"]
        if cell_position isa AbstractVector && size(data, 2) == length(cell_position)
            return (cell_position * 10.0^6, data, "Position  /  μm")
        end
    end

    if position isa AbstractVector && size(data, 2) == length(position)
        return (position * 10.0^6, data, "Position  /  μm")
    end

    x = component_x_coordinates(position)
    if size(data, 2) != length(x)
        error("Could not match position information to data with shape $(size(data)).")
    end
    return collapse_profile_to_x(x, data)
end

function component_x_coordinates(position)
    pp = physical_representation(position)
    primitives = plot_primitives(pp, :meshscatter)
    return primitives.points[:, 1]
end

function collapse_profile_to_x(x_raw, data)
    order = sortperm(x_raw)
    x_sorted = x_raw[order]
    data_sorted = data[:, order]
    n_steps = size(data_sorted, 1)

    x_vals = Float64[]
    columns = Vector{Vector{Float64}}()
    i = 1
    while i <= length(x_sorted)
        j = i
        xi = round(x_sorted[i], sigdigits = 8)
        while j < length(x_sorted) && round(x_sorted[j + 1], sigdigits = 8) == xi
            j += 1
        end
        push!(x_vals, mean(x_sorted[i:j]) * 10.0^6)
        block = data_sorted[:, i:j]
        push!(columns, vec(sum(block, dims = 2)) ./ size(block, 2))
        i = j + 1
    end

    profile = hcat(columns...)'
    return (x_vals, profile', "x-position  /  μm")
end

function BattMo.plot_thermal_source_contributions_impl(
        time, source_parts;
        total_source = nothing,
        include_residual = true,
        normalize = false,
        new_window = true,
    )

    nt = length(time)
    if length(source_parts) != nt
        error("length(source_parts) must match length(time). Got $(length(source_parts)) and $nt.")
    end
    time_h = time ./ 3600

    labels = Symbol[]
    for step_sources in source_parts
        for k in keys(step_sources)
            if !(k in labels)
                push!(labels, k)
            end
        end
    end

    # Enforce a stable legend/source ordering.
    preferred_order = [
        "OhmicCurrentCollector (pos)",
        "OhmicCurrentCollector (neg)",
        "OhmicActiveMaterial (pos)",
        "OhmicActiveMaterial (neg)",
        "OhmicElectrolyte (elyte)",
        "ReactionReversible (pos)",
        "ReactionReversible (neg)",
        "ReactionIrreversible (pos)",
        "ReactionIrreversible (neg)",
        "DiffusionElectrolyte (elyte)",
    ]
    ordered_labels = Symbol[]
    for name in preferred_order
        l = Symbol(name)
        if l in labels
            push!(ordered_labels, l)
        end
    end
    for l in labels
        if !(l in ordered_labels)
            push!(ordered_labels, l)
        end
    end
    labels = ordered_labels

    pretty_label_map = Dict(
        Symbol("OhmicCurrentCollector (pos)") => "Ohmic current collector (pos)",
        Symbol("OhmicCurrentCollector (neg)") => "Ohmic current collector (neg)",
        Symbol("OhmicActiveMaterial (pos)") => "Ohmic active material (pos)",
        Symbol("OhmicActiveMaterial (neg)") => "Ohmic active material (neg)",
        Symbol("OhmicElectrolyte (elyte)") => "Ohmic (elyte)",
        Symbol("ReactionReversible (pos)") => "Reaction reversible (pos)",
        Symbol("ReactionReversible (neg)") => "Reaction reversible (neg)",
        Symbol("ReactionIrreversible (pos)") => "Reaction irreversible (pos)",
        Symbol("ReactionIrreversible (neg)") => "Reaction irreversible (neg)",
        Symbol("DiffusionElectrolyte (elyte)") => "Diffusion (elyte)",
    )
    pretty_label(label::Symbol) = get(pretty_label_map, label, String(label))

    contributions = Dict{Symbol, Vector{Float64}}()
    for label in labels
        contributions[label] = zeros(Float64, nt)
    end

    for it in 1:nt
        step_sources = source_parts[it]
        for label in labels
            if haskey(step_sources, label)
                val = step_sources[label]
                mask = .!isnan.(val)
                contributions[label][it] = any(mask) ? sum(val[mask]) : 0.0
            end
        end
    end

    total_trace = nothing
    if !isnothing(total_source)
        if length(total_source) != nt
            error("length(total_source) must match length(time). Got $(length(total_source)) and $nt.")
        end
        total_trace = zeros(Float64, nt)
        for it in 1:nt
            step_total = total_source[it]
            total_trace[it] = step_total isa Number ? Float64(step_total) : sum(step_total)
        end

        if include_residual
            reconstructed = zeros(Float64, nt)
            for label in labels
                reconstructed .+= contributions[label]
            end
            contributions[:Residual] = total_trace .- reconstructed
            push!(labels, :Residual)
        end
    end

    if normalize
        if isnothing(total_trace)
            total_trace = zeros(Float64, nt)
            for label in labels
                total_trace .+= contributions[label]
            end
        end
        for label in labels
            contributions[label] = [abs(total_trace[i]) > 0 ? 100 * contributions[label][i] / total_trace[i] : 0.0 for i in 1:nt]
        end
    end

    if isnothing(total_trace)
        total_trace = zeros(Float64, nt)
        for label in labels
            total_trace .+= contributions[label]
        end
    end

    # Assign deterministic unique colors for all final visible source labels
    # (after optional residual insertion).
    fixed_colors = Dict{Symbol, Any}(
        Symbol("OhmicCurrentCollector (pos)") => Makie.RGBf(0.86, 0.37, 0.34),
        Symbol("OhmicCurrentCollector (neg)") => Makie.RGBf(0.95, 0.62, 0.29),
        Symbol("OhmicActiveMaterial (pos)") => Makie.RGBf(0.99, 0.82, 0.32),
        Symbol("OhmicActiveMaterial (neg)") => Makie.RGBf(0.63, 0.79, 0.36),
        Symbol("OhmicElectrolyte (elyte)") => Makie.RGBf(0.27, 0.73, 0.58),
        Symbol("ReactionReversible (pos)") => Makie.RGBf(0.3, 0.67, 0.88),
        Symbol("ReactionReversible (neg)") => Makie.RGBf(0.35, 0.49, 0.89),
        Symbol("ReactionIrreversible (pos)") => Makie.RGBf(0.55, 0.41, 0.82),
        Symbol("ReactionIrreversible (neg)") => Makie.RGBf(0.86, 0.44, 0.67),
        Symbol("DiffusionElectrolyte (elyte)") => Makie.RGBf(0.62, 0.54, 0.47),
        :Residual => Makie.RGBf(0.45, 0.45, 0.45),
    )
    fallback_palette = Makie.to_colormap(Makie.cgrad(:tab20, max(length(labels), 1), categorical = true))
    label_colors = Dict{Symbol, Any}()
    for (i, label) in enumerate(labels)
        label_colors[label] = get(fixed_colors, label, fallback_palette[i])
    end

    # Accumulate each contribution in time (trapezoidal rule).
    accumulated = Dict{Symbol, Vector{Float64}}()
    for label in labels
        if nt < 2
            accumulated[label] = zeros(Float64, nt)
        else
            accumulated[label] = BattMo.cumtrapz(time, contributions[label])
        end
    end

    if nt < 2
        total_accumulated = zeros(Float64, nt)
    else
        total_accumulated = BattMo.cumtrapz(time, total_trace)
    end

    fig = Figure(size = (1400, 850))

    top_ylabel = normalize ? "Heat production  /  %" : "Heat production  /  W"
    ax_total = Axis(
        fig[1, 1],
        title = "Total heat production",
        xlabel = "Time  /  h",
        ylabel = top_ylabel,
        titlesize = 30,
        xlabelsize = 24,
        ylabelsize = 24,
        xticklabelsize = 20,
        yticklabelsize = 20,
        ytickformat = values -> [_sci_tick(v; digits = 1) for v in values]
    )

    # Stacked signed areas for instantaneous source contributions.
    cum_pos = zeros(Float64, nt)
    cum_neg = zeros(Float64, nt)
    for label in labels
        v = contributions[label]
        y1 = similar(v)
        y2 = similar(v)
        for i in eachindex(v)
            if v[i] >= 0
                y1[i] = cum_pos[i]
                y2[i] = cum_pos[i] + v[i]
                cum_pos[i] = y2[i]
            else
                y1[i] = cum_neg[i]
                y2[i] = cum_neg[i] + v[i]
                cum_neg[i] = y2[i]
            end
        end
        band!(ax_total, time_h, y1, y2, label = pretty_label(label), color = label_colors[label], alpha = 0.65)
    end
    lines!(ax_total, time_h, total_trace, color = :black, linewidth = 4, linestyle = :dash, label = "Total")
    Legend(fig[1, 2], ax_total, tellheight = false, labelsize = 18)

    bottom_ylabel = normalize ? "Accumulated contribution  /  %-s" : "Accumulated heat  /  J"
    ax_acc = Axis(
        fig[2, 1],
        title = "Accumulation of individual heat sources",
        xlabel = "Time  /  h",
        ylabel = bottom_ylabel,
        titlesize = 30,
        xlabelsize = 24,
        ylabelsize = 24,
        xticklabelsize = 20,
        yticklabelsize = 20
    )

    # Stacked signed areas for accumulated source contributions.
    cum_acc_pos = zeros(Float64, nt)
    cum_acc_neg = zeros(Float64, nt)
    for label in labels
        v = accumulated[label]
        y1 = similar(v)
        y2 = similar(v)
        for i in eachindex(v)
            if v[i] >= 0
                y1[i] = cum_acc_pos[i]
                y2[i] = cum_acc_pos[i] + v[i]
                cum_acc_pos[i] = y2[i]
            else
                y1[i] = cum_acc_neg[i]
                y2[i] = cum_acc_neg[i] + v[i]
                cum_acc_neg[i] = y2[i]
            end
        end
        band!(ax_acc, time_h, y1, y2, label = pretty_label(label), color = label_colors[label], alpha = 0.65)
    end
    lines!(ax_acc, time_h, total_accumulated, color = :black, linewidth = 4, linestyle = :dash, label = "Accumulated/total")
    Legend(fig[2, 2], ax_acc, tellheight = false, labelsize = 18)

    if new_window
        BattMo.independent_figure(fig)
    end
    return fig
end

function BattMo.plot_hessian_eigenvectors_impl(report; new_window = true, title = "Eigenvectors of the Hessian")
    vectors = report.eigenvectors
    n = length(report.names)
    mode_labels = [
        "$(m)\nλ = $(_sci_tick(report.eigenvalues[m]; digits = 2))\n± $(round(report.mode_halfwidth[m]; sigdigits = 2)) dec"
            for m in 1:n
    ]
    fig = Figure(size = (260 + 110 * n, 200 + 60 * n))
    ax = Axis(
        fig[1, 1];
        title,
        xlabel = "Eigenvector, by ascending eigenvalue",
        ylabel = "Parameter, log10",
        xticks = (1:n, mode_labels),
        yticks = (1:n, report.names),
        yreversed = true,
    )
    # Columns of `vectors` are the eigenvectors: plot them as columns, parameters as rows.
    heatmap = Makie.heatmap!(
        ax, 1:n, 1:n, permutedims(vectors);
        colormap = Makie.cgrad([:blue, :white, :red]),
        colorrange = (-1, 1),
    )
    for m in 1:n, i in 1:n
        value = vectors[i, m]
        text_color = :black
        if abs(value) > 0.55
            text_color = :white
        end
        # Adding zero turns a rounded -0.0 into 0.0.
        label = string(round(value; digits = 2) + 0.0)
        Makie.text!(ax, m, i; text = label, align = (:center, :center), color = text_color)
    end
    Colorbar(fig[1, 2], heatmap; label = "Component")
    if new_window
        BattMo.independent_figure(fig)
    end
    return fig
end

function BattMo.plot_output_sensitivities_impl(sensitivities; new_window = true)
    hour = si_unit("hour")
    milli = si_unit("milli")
    time = sensitivities.time ./ hour
    names = sensitivities.names
    n = length(names)
    fig = Figure(size = (900, 300 + 170 * n))
    ax_voltage = Axis(fig[1, 2]; ylabel = "Voltage / V")
    lines!(ax_voltage, time, sensitivities.observed; color = :black, linestyle = :dash, label = "Experiment")
    lines!(ax_voltage, time, sensitivities.voltage; label = "Simulation")
    axislegend(ax_voltage; position = :lb)
    Makie.hidexdecorations!(ax_voltage; grid = false)
    # One panel per parameter, each with its own scale: the shape of a curve tells which data inform the parameter,
    # and parameters with curves of the same shape are hard to tell apart.
    axes = [ax_voltage]
    for (j, name) in enumerate(names)
        ax = Axis(fig[j + 1, 2]; ylabel = name)
        lines!(ax, time, sensitivities.sensitivities[:, j] ./ milli)
        if j < n
            Makie.hidexdecorations!(ax; grid = false)
        else
            ax.xlabel = "Time / h"
        end
        push!(axes, ax)
    end
    Label(
        fig[2:(n + 1), 1],
        Makie.rich("dV/dlog10(p) / mV⋅decade", Makie.superscript("-1"));
        rotation = pi / 2,
        tellheight = false,
    )
    Makie.linkxaxes!(axes...)
    if new_window
        BattMo.independent_figure(fig)
    end
    return fig
end

end # module
