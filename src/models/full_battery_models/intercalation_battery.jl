abstract type IntercalationBattery <: Battery end

function setup_multimodel(model::IntercalationBattery, submodels, input; use_groups = false)

    if !haskey(model.settings, "CurrentCollectors")
        groups = nothing

        if haskey(model.settings, "ThermalModel") && model.settings["ThermalModel"] == "Coupled"
            multimodel = MultiModel(
                (
                    NegativeElectrodeActiveMaterial = submodels.model_neam,
                    Electrolyte = submodels.model_elyte,
                    PositiveElectrodeActiveMaterial = submodels.model_peam,
                    ThermalModel = submodels.model_thermal,
                    Control = submodels.model_control,
                ),
                Val(:IntercalationBattery);
                groups = groups
            )

        else
            multimodel = MultiModel(
                (
                    NegativeElectrodeActiveMaterial = submodels.model_neam,
                    Electrolyte = submodels.model_elyte,
                    PositiveElectrodeActiveMaterial = submodels.model_peam,
                    Control = submodels.model_control,
                ),
                Val(:IntercalationBattery);
                groups = groups
            )
        end
    else

        if haskey(model.settings, "ThermalModel") && model.settings["ThermalModel"] == "Coupled"
            models = (
                NegativeElectrodeCurrentCollector = submodels.model_necc,
                NegativeElectrodeActiveMaterial = submodels.model_neam,
                Electrolyte = submodels.model_elyte,
                PositiveElectrodeActiveMaterial = submodels.model_peam,
                PositiveElectrodeCurrentCollector = submodels.model_pecc,
                ThermalModel = submodels.model_thermal,
                Control = submodels.model_control,
            )

        else
            models = (
                NegativeElectrodeCurrentCollector = submodels.model_necc,
                NegativeElectrodeActiveMaterial = submodels.model_neam,
                Electrolyte = submodels.model_elyte,
                PositiveElectrodeActiveMaterial = submodels.model_peam,
                PositiveElectrodeCurrentCollector = submodels.model_pecc,
                Control = submodels.model_control,
            )
        end

        if use_groups
            groups = ones(Int64, length(models))
            # Should be Control
            groups[end] = 2
            reduction = :schur_apply
        else
            groups = nothing
            reduction = :reduction
        end

        multimodel = MultiModel(
            models,
            Val(:IntercalationBattery);
            groups = groups, reduction = reduction,
        )

    end

    model.multimodel = multimodel

    return model

end

function setup_volume_fractions!(model_neam, model_peam, model_elyte, grids, coupling)
    Nelyte = number_of_cells(grids["Electrolyte"])

    names = (
        (:NegativeElectrodeActiveMaterial, "NegativeElectrodeActiveMaterial", model_neam),
        (:PositiveElectrodeActiveMaterial, "PositiveElectrodeActiveMaterial", model_peam),
    )

    vfracs = map(x -> x[3].system[:volume_fraction], names)
    separator_porosity = model_elyte.system[:separator_porosity]

    T = Base.promote_type(map(typeof, vfracs)..., typeof(separator_porosity))

    vfelyte = zeros(T, Nelyte)
    vfseparator = zeros(T, Nelyte)

    for (i, (_, stringName, ammodel)) in enumerate(names)
        ncell = number_of_cells(grids[stringName])
        vf = vfracs[i]
        ammodel.domain.representation[:volumeFraction] = vf * ones(ncell)
        elytecells = coupling[stringName]["cells"]
        vfelyte[elytecells] .= 1 - vf
    end

    elytecells = coupling["Separator"]["cells"]

    vfelyte[elytecells] .= separator_porosity * ones()
    vfseparator[elytecells] .= (1 - separator_porosity)

    model_elyte.domain.representation[:volumeFraction] = vfelyte
    model_elyte.domain.representation[:separator_volume_fraction] = vfseparator

    return nothing
end

"""
    electrolyte_bruggeman_coefficients(bruggeman)

Electrolyte Bruggeman coefficients in the negative electrode, separator and positive electrode. The input is
either one value, used in all three regions, or one value per region. The per-region dictionary of the cell
parameters reaches this function as a `NamedTuple`, since the electrolyte parameters are stored as immutable
storage.
"""
function electrolyte_bruggeman_coefficients(bruggeman::Real)
    return (NegativeElectrode = bruggeman, Separator = bruggeman, PositiveElectrode = bruggeman)
end

function electrolyte_bruggeman_coefficients(bruggeman::NamedTuple)
    return (
        NegativeElectrode = bruggeman.NegativeElectrode,
        Separator = bruggeman.Separator,
        PositiveElectrode = bruggeman.PositiveElectrode,
    )
end

"""
    setup_electrolyte_bruggeman_coefficients!(model_elyte, grids, coupling)

Store the Bruggeman coefficient of each electrolyte cell, taken from the region the cell lies in.
"""
function setup_electrolyte_bruggeman_coefficients!(model_elyte, grids, coupling)
    coefficients = electrolyte_bruggeman_coefficients(model_elyte.system[:bruggeman])

    bruggeman = zeros(promote_type(map(typeof, values(coefficients))...), number_of_cells(grids["Electrolyte"]))
    bruggeman[coupling["NegativeElectrodeActiveMaterial"]["cells"]] .= coefficients.NegativeElectrode
    bruggeman[coupling["Separator"]["cells"]] .= coefficients.Separator
    bruggeman[coupling["PositiveElectrodeActiveMaterial"]["cells"]] .= coefficients.PositiveElectrode

    model_elyte.domain.representation[:bruggemanCoefficient] = bruggeman

    return nothing
end

function setup_effective_thermal_conductivities!(input, battery_models)
    cell_parameters = input.cell_parameters

    for elde in ("NegativeElectrode", "PositiveElectrode")
        am_key = string(elde, "ActiveMaterial")
        ammodel = battery_models[am_key]
        ammodel.domain.representation[:effective_thermal_conductivity] = compute_effective_thermal_conductivity(ammodel.system.params, cell_parameters[elde])
    end

    elytemodel = battery_models["Electrolyte"]
    elytemodel.domain.representation[:effective_thermal_conductivity] = effective_electrolyte_thermal_conductivity(elytemodel, cell_parameters["Electrolyte"])

    if haskey(battery_models, "NegativeElectrodeCurrentCollector") && !isnothing(battery_models["NegativeElectrodeCurrentCollector"])
        battery_models["NegativeElectrodeCurrentCollector"].domain.representation[:effective_thermal_conductivity] = cell_parameters["NegativeElectrode"]["CurrentCollector"]["ThermalConductivity"]
    end

    if haskey(battery_models, "PositiveElectrodeCurrentCollector") && !isnothing(battery_models["PositiveElectrodeCurrentCollector"])
        battery_models["PositiveElectrodeCurrentCollector"].domain.representation[:effective_thermal_conductivity] = cell_parameters["PositiveElectrode"]["CurrentCollector"]["ThermalConductivity"]
    end

    return nothing
end

function setup_submodels(model::IntercalationBattery, input, grids, couplings; global_maps = nothing, kwargs...)

    if haskey(model.settings, "CurrentCollectors")
        include_cc = true
        model_necc = setup_ne_current_collector(model, input, grids, couplings)
        model_pecc = setup_pe_current_collector(model, input, grids, couplings)
    else
        include_cc = false
        model_necc = nothing
        model_pecc = nothing
    end

    model_neam = setup_active_material(model, :NegativeElectrodeActiveMaterial, input, grids, couplings)
    model_peam = setup_active_material(model, :PositiveElectrodeActiveMaterial, input, grids, couplings)
    if get(model.settings, "OCPHysteresis", nothing) == "OneState" && !any(has_ocp_hysteresis, (model_neam, model_peam))
        throw(ArgumentError("OCPHysteresis is \"OneState\", but neither ActiveMaterial gives $(OCP_HYSTERESIS_INPUT.ocp_lithiation) and $(OCP_HYSTERESIS_INPUT.ocp_delithiation)."))
    end

    model_elyte = setup_electrolyte(model, input, grids)
    model_sep = setup_separator(model, input, grids)
    setup_volume_fractions!(model_neam, model_peam, model_elyte, grids, couplings["Electrolyte"])
    setup_electrolyte_bruggeman_coefficients!(model_elyte, grids, couplings["Electrolyte"])

    battery_models = Dict(
        "NegativeElectrodeActiveMaterial" => model_neam,
        "PositiveElectrodeActiveMaterial" => model_peam,
        "NegativeElectrodeCurrentCollector" => model_necc,
        "PositiveElectrodeCurrentCollector" => model_pecc,
        "Electrolyte" => model_elyte,
        "Separator" => model_sep
    )


    if haskey(model.settings, "ThermalModel")

        setup_effective_thermal_conductivities!(input, battery_models)

        if model.settings["ThermalModel"] == "Coupled"

            model_thermal, _ = setup_thermal_model(model, battery_models, input, grids, global_maps)
        end
    end

    model_control = setup_control_model(input, model_neam, model_peam; kwargs...)

    if haskey(model.settings, "ThermalModel") && model.settings["ThermalModel"] == "Coupled"
        submodels = (
            model_neam = model_neam,
            model_peam = model_peam,
            model_necc = model_necc,
            model_pecc = model_pecc,
            model_elyte = model_elyte,
            model_thermal = model_thermal,
            model_control = model_control,
        )
    else
        submodels = (
            model_neam = model_neam,
            model_peam = model_peam,
            model_necc = model_necc,
            model_pecc = model_pecc,
            model_elyte = model_elyte,
            model_control = model_control,
        )
    end
    return submodels

end

function get_sequence_rate_capacity(cycling_protocol, default_capacity, con)
    if haskey(cycling_protocol, "RateCapacity")
        return cycling_protocol["RateCapacity"] * con.hour
    else
        return default_capacity
    end
end

function setup_control_model(input, model_neam, model_peam; T = Float64)

    cycling_protocol = input.cycling_protocol
    model_settings = input.model_settings

    use_ramp_up = haskey(model_settings, "RampUp")

    protocol = cycling_protocol["Protocol"]

    cap = min(computeElectrodeCapacity(model_neam, :NegativeElectrodeActiveMaterial), computeElectrodeCapacity(model_peam, :PositiveElectrodeActiveMaterial))
    con = Constants()

    if protocol == "CC"

        initial_control = cycling_protocol["InitialControl"]

        number_of_cycles = cycling_protocol["TotalNumberOfCycles"]

        DRate = get(cycling_protocol, "DRate", 0.0)
        CRate = get(cycling_protocol, "CRate", 0.0)

        # Capacity goes into actual realized rates, so check the type for AD/promotion
        T_i = promote_type(typeof(DRate), typeof(CRate), typeof(cap), T)

        policy = CCPolicy(
            number_of_cycles,
            initial_control,
            cycling_protocol["LowerVoltageLimit"],
            cycling_protocol["UpperVoltageLimit"],
            use_ramp_up,
            T = T_i,
        )


    elseif protocol == "CCCV"

        cv_current_cutoff = get(cycling_protocol, "CVCurrentCutoff", missing)
        if isnothing(cv_current_cutoff)
            cv_current_cutoff = missing
        end

        policy = CyclingCVPolicy(
            cycling_protocol["LowerVoltageLimit"],
            cycling_protocol["UpperVoltageLimit"],
            cycling_protocol["CurrentChangeLimit"],
            cycling_protocol["VoltageChangeLimit"],
            cycling_protocol["InitialControl"],
            cycling_protocol["TotalNumberOfCycles"];
            use_ramp_up = use_ramp_up,
            cv_current_cutoff = cv_current_cutoff,
        )

    elseif protocol == "Function"

        function_name = cycling_protocol["FunctionName"]
        file_path = get(cycling_protocol, "FilePath", nothing)

        policy = FunctionPolicy(function_name; file_path)

    elseif protocol == "InputCurrentSeries"

        times = cycling_protocol["Times"]
        currents = cycling_protocol["Currents"]
        lower_v = cycling_protocol["LowerVoltageLimit"]
        upper_v = cycling_protocol["UpperVoltageLimit"]

        policy = InputCurrentPolicy(times, currents, lower_v, upper_v)

    elseif protocol == "Rest"

        policy = RestPolicy(cycling_protocol["Duration"])

    elseif protocol == "Sequence"

        cap = get_sequence_rate_capacity(cycling_protocol, cap, con)
        steps = AbstractSequenceStep[]
        ImaxDischarge = zero(cap / con.hour)
        ImaxCharge = zero(cap / con.hour)

        for step in cycling_protocol["Steps"]
            step_protocol = step["Protocol"]

            if step_protocol == "CC"
                DRate = get(step, "DRate", 0.0)
                CRate = get(step, "CRate", 0.0)
                Idis = (cap / con.hour) * DRate
                Ichg = (cap / con.hour) * CRate
                ImaxDischarge = max(ImaxDischarge, Idis)
                ImaxCharge = max(ImaxCharge, Ichg)

                # An optional relative VoltageTolerance widens the band around the voltage limit in which a time step
                # may end the step; near an empty or full electrode the default band can be too narrow to land in.
                tolerance = get(step, "VoltageTolerance", nothing)
                tolerances = isnothing(tolerance) ? (;) : (; tolerances = Dict("discharging" => tolerance, "charging" => tolerance))
                step_policy = CCPolicy(
                    get(step, "TotalNumberOfCycles", 0),
                    step["InitialControl"],
                    step["LowerVoltageLimit"],
                    step["UpperVoltageLimit"],
                    use_ramp_up;
                    ImaxDischarge = Idis,
                    ImaxCharge = Ichg,
                    T = promote_type(typeof(Idis), typeof(Ichg), typeof(step["LowerVoltageLimit"]), typeof(step["UpperVoltageLimit"])),
                    tolerances...,
                )
                if use_ramp_up
                    Imax = step["InitialControl"] == "charging" ? Ichg : Idis
                    tup = Float64(input.simulation_settings["RampUpTime"])
                    step_policy.current_function = time -> currentFun(time, Imax, tup)
                end
                # An optional duration ends the step at a fixed time. With ramp-up, part of the charge passes at the
                # start of the next step, as the current ramps from the CC value.
                push!(steps, PolicyStep(step_policy; duration = get(step, "Duration", nothing)))

            elseif step_protocol == "CCCV"
                DRate = step["DRate"]
                CRate = step["CRate"]
                Idis = (cap / con.hour) * DRate
                Ichg = (cap / con.hour) * CRate
                ImaxDischarge = max(ImaxDischarge, Idis)
                ImaxCharge = max(ImaxCharge, Ichg)

                cv_current_cutoff = get(step, "CVCurrentCutoff", missing)
                if isnothing(cv_current_cutoff)
                    cv_current_cutoff = missing
                end

                step_policy = CyclingCVPolicy(
                    step["LowerVoltageLimit"],
                    step["UpperVoltageLimit"],
                    step["CurrentChangeLimit"],
                    step["VoltageChangeLimit"],
                    step["InitialControl"],
                    get(step, "TotalNumberOfCycles", 1);
                    ImaxDischarge = Idis,
                    ImaxCharge = Ichg,
                    use_ramp_up = use_ramp_up,
                    rampup_time = use_ramp_up ? Float64(input.simulation_settings["RampUpTime"]) : zero(Idis),
                    cv_current_cutoff = cv_current_cutoff,
                )
                if use_ramp_up
                    Imax = step["InitialControl"] == "charging" ? Ichg : Idis
                    tup = Float64(input.simulation_settings["RampUpTime"])
                    step_policy.current_function = time -> currentFun(time, Imax, tup)
                end
                # Optionally, the step ends when the current of its CV phase reaches the cutoff (a charge only).
                end_after_cv = get(step, "EndAfterConstantVoltage", false)
                if end_after_cv && ismissing(cv_current_cutoff)
                    error("A CCCV sequence step with EndAfterConstantVoltage needs a CVCurrentCutoff.")
                end
                if end_after_cv && step["InitialControl"] != "charging"
                    error("A CCCV sequence step with EndAfterConstantVoltage must have InitialControl charging.")
                end
                push!(steps, PolicyStep(step_policy; duration = get(step, "Duration", nothing), end_after_cv))

            elseif step_protocol == "Rest"
                push!(steps, PolicyStep(RestPolicy(step["Duration"])))

            else
                error("Sequence step protocol $step_protocol not recognized.")
            end
        end

        rampup_time = use_ramp_up ? Float64(input.simulation_settings["RampUpTime"]) : zero(ImaxDischarge)
        policy = SequencePolicy(steps, ImaxDischarge, ImaxCharge, use_ramp_up, rampup_time)

    else

        error("controlPolicy not recognized.")

    end

    sys_control = CurrentAndVoltageSystem(policy)
    domain_control = CurrentAndVoltageDomain()
    model_control = SimulationModel(domain_control, sys_control)

    return model_control

end

function setup_volume_fractions!(model::IntercalationBattery, grids, coupling)
    multimodel = model.multimodel
    return setup_volume_fractions!(
        multimodel[:NegativeElectrodeActiveMaterial],
        multimodel[:PositiveElectrodeActiveMaterial],
        multimodel[:Electrolyte],
        grids,
        coupling,
    )
end

function normalize_path(path::AbstractString)
    return normpath(replace(path, '\\' => '/'))
end

function setup_electrolyte(model::IntercalationBattery, input, grids)
    params = JutulStorage()

    cell_parameters = input.cell_parameters
    inputparams_elyte = cell_parameters["Electrolyte"]
    base_path = isnothing(cell_parameters.source_path) ? "" : dirname(cell_parameters.source_path)

    params[:transference] = inputparams_elyte["TransferenceNumber"]
    params[:charge] = inputparams_elyte["ChargeNumber"]
    params[:separator_porosity] = cell_parameters["Separator"]["Porosity"]
    params[:bruggeman] = cell_parameters["Electrolyte"]["BruggemanCoefficient"]
    params[:electrolyte_density] = inputparams_elyte["Density"]
    params[:separator_density] = cell_parameters["Separator"]["Density"]

    # setup diffusion coefficient function
    if haskey(inputparams_elyte, "DiffusionCoefficient")

        func, func_type = setup_function(base_path, inputparams_elyte["DiffusionCoefficient"], "Electrolyte", "DiffusionCoefficient")

        params[:diffusion_coefficient_func] = func
        params[:diffusion_coefficient_func_type] = func_type

    end
    # setup conductivity function
    if haskey(inputparams_elyte, "IonicConductivity")

        func, func_type = setup_function(base_path, inputparams_elyte["IonicConductivity"], "Electrolyte", "IonicConductivity")

        params[:ionic_conductivity_func] = func
        params[:ionic_conductivity_func_type] = func_type

    end

    elyte = Electrolyte(params)

    model_elyte = setup_component(grids["Electrolyte"], elyte, flow_discretization = input.model_settings["PotentialFlowDiscretization"])

    return model_elyte
end

function setup_separator(model::IntercalationBattery, input, grids)
    params = JutulStorage()

    cell_parameters = input.cell_parameters
    inputparams_sep = cell_parameters["Separator"]
    base_path = isnothing(cell_parameters.source_path) ? "" : dirname(cell_parameters.source_path)

    params[:separator_porosity] = cell_parameters["Separator"]["Porosity"]
    params[:bruggeman] = cell_parameters["Separator"]["BruggemanCoefficient"]
    params[:density] = cell_parameters["Separator"]["Density"]

    separator = Separator(params)

    model_separator = setup_component(grids["Separator"], separator, flow_discretization = input.model_settings["PotentialFlowDiscretization"])

    return model_separator
end


function setup_ne_current_collector(model, input, grids, couplings)
    grid = grids["NegativeElectrodeCurrentCollector"]
    coupling = couplings["NegativeElectrodeCurrentCollector"]

    boundary = coupling["External"]
    necc_params = JutulStorage()
    necc_params[:density] = input.cell_parameters["NegativeElectrode"]["CurrentCollector"]["Density"]

    sys_necc = CurrentCollector(necc_params)
    model_necc = setup_component(
        grid,
        sys_necc,
        dirichletBoundary = boundary,
        flow_discretization = input.model_settings["PotentialFlowDiscretization"],
    )

    return model_necc
end

function setup_pe_current_collector(model, input, grids, couplings)
    grid = grids["PositiveElectrodeCurrentCollector"]
    pecc_params = JutulStorage()
    pecc_params[:density] = input.cell_parameters["PositiveElectrode"]["CurrentCollector"]["Density"]

    sys_pecc = CurrentCollector(pecc_params)

    model_pecc = setup_component(
        grid, sys_pecc,
        flow_discretization = input.model_settings["PotentialFlowDiscretization"],
    )

    return model_pecc
end

function compute_volume_fraction(codict)
    # We compute the volume fraction form the coating data

    am = "ActiveMaterial"
    bd = "Binder"
    ad = "ConductiveAdditive"

    compnames = [am, bd, ad]

    # Do it this way since values could be AD.
    get_specific_volume(compname) = codict[compname]["MassFraction"] / codict[compname]["Density"]
    specificVolumes = map(get_specific_volume, compnames)

    sumSpecificVolumes = sum(specificVolumes)
    volumeFractions = [sv / sumSpecificVolumes for sv in specificVolumes]

    effectiveDensity = codict["Coating"]["EffectiveDensity"]
    volumeFraction = sumSpecificVolumes * effectiveDensity

    return volumeFraction, volumeFractions, effectiveDensity

end

"""
Helper function to setup the active materials
"""
function setup_active_material(model::IntercalationBattery, name::Symbol, input, grids, couplings)

    stringNames = Dict(
        :NegativeElectrodeActiveMaterial => "NegativeElectrode",
        :PositiveElectrodeActiveMaterial => "PositiveElectrode",
    )

    stringName = stringNames[name]

    cell_parameters = input.cell_parameters

    base_path = isnothing(cell_parameters.source_path) ? "" : dirname(cell_parameters.source_path)

    inputparams_electrode = cell_parameters[stringName]
    inputparams_active_material = cell_parameters[stringName]["ActiveMaterial"]

    am_params = JutulStorage()
    vf, vfs, eff_dens = compute_volume_fraction(inputparams_electrode)
    am_params[:volume_fraction] = vf
    am_params[:volume_fractions] = vfs
    am_params[:effective_density] = eff_dens

    am_params[:n_charge_carriers] = inputparams_active_material["NumberOfElectronsTransfered"]
    am_params[:charge_transfer_coefficient] = inputparams_active_material["ChargeTransferCoefficient"]
    am_params[:maximum_concentration] = inputparams_active_material["MaximumConcentration"]
    am_params[:volumetric_surface_area] = inputparams_active_material["VolumetricSurfaceArea"]
    am_params[:theta0] = inputparams_active_material["StoichiometricCoefficientAtSOC0"]
    am_params[:theta100] = inputparams_active_material["StoichiometricCoefficientAtSOC100"]

    am_params[:setting_temperature_dependence] = get(model.settings, "TemperatureDependence", nothing)
    am_params[:setting_butler_volmer] = get(model.settings, "ButlerVolmer", nothing)

    am_params[:reference_temperature] = get(cell_parameters["Cell"], "ReferenceTemperature", DEFAULT_REFERENCE_TEMPERATURE)

    if am_params[:setting_temperature_dependence] == "Arrhenius"
        am_params[:activation_energy_of_diffusion] = inputparams_active_material["ActivationEnergyOfDiffusion"]
        am_params[:activation_energy_of_reaction] = inputparams_active_material["ActivationEnergyOfReaction"]
    end

    if haskey(inputparams_active_material, "ReactionRateConstant")
        func, func_type = setup_function(base_path, inputparams_active_material["ReactionRateConstant"], "ActiveMaterial", "ReactionRateConstant")

        am_params[:reaction_rate_constant_func] = func
        am_params[:reaction_rate_constant_func_type] = func_type

    end

    if haskey(inputparams_active_material, "OpenCircuitPotential")

        func, func_type = setup_function(base_path, inputparams_active_material["OpenCircuitPotential"], "ActiveMaterial", "OpenCircuitPotential")

        am_params[:ocp_func] = func
        am_params[:ocp_func_type] = func_type

    end

    hysteresis = get(model.settings, "OCPHysteresis", nothing) == "OneState" &&
        setup_ocp_hysteresis_parameters!(am_params, inputparams_active_material, base_path, stringName)
    if hysteresis && get(model.settings, "TransportInSolid", nothing) != "FullDiffusion"
        throw(ArgumentError("OCP hysteresis of $stringName needs the full solid diffusion model (TransportInSolid = \"FullDiffusion\")."))
    end

    if haskey(model.settings, "ThermalModel") && model.settings["ThermalModel"] == "Sequential"

        if !haskey(inputparams_active_material, "IncludeEntropyChange")
            am_params[:include_entropy_change] = true
        else
            am_params[:include_entropy_change] = inputparams_active_material["IncludeEntropyChange"]
        end

        if am_params[:include_entropy_change]

            func, func_type = setup_function(base_path, inputparams_active_material["EntropyChange"], "ActiveMaterial", "EntropyChange")

            am_params[:entropy_change_func] = func
            am_params[:entropy_change_func_type] = func_type

        end

    else

        am_params[:include_entropy_change] = false

    end

    if haskey(model.settings, "TransportInSolid") && model.settings["TransportInSolid"] == "FullDiffusion"
        rp = inputparams_active_material["ParticleRadius"]
        N = Int64(input.simulation_settings[stringName * "ParticleGridPoints"])

        # The solid diffusion coefficient is evaluated during the simulation, at the
        # surface concentration and temperature of each cell (update_diffusion_coefficient!)
        haskey(inputparams_active_material, "DiffusionCoefficient") || error("$stringName → ActiveMaterial → DiffusionCoefficient is required for the full solid diffusion model.")

        func, func_type = setup_function(base_path, inputparams_active_material["DiffusionCoefficient"], "ActiveMaterial", "DiffusionCoefficient")

        am_params[:diffusion_coefficient_func] = func
        am_params[:diffusion_coefficient_func_type] = func_type

        if haskey(model.settings, "SEIModel") && model.settings["SEIModel"] == "Bolay" && haskey(inputparams_electrode, "Interphase")
            label = :sei
            fds = [
                "InitialThickness",
                "InitialPotentialDrop",
                "StoichiometricCoefficient",
                "MolarVolume",
                "ElectronicDiffusionCoefficient",
                "InterstitialConcentration",
                "IonicConductivity",
            ]
            for fd in fds
                value = inputparams_electrode["Interphase"][fd]
                nonnegative = fd in ("ElectronicDiffusionCoefficient", "InterstitialConcentration")
                valid = value isa Real && isfinite(value) && (nonnegative ? value >= 0 : value > 0)
                if !valid
                    bound = nonnegative ? "nonnegative" : "positive"
                    throw(ArgumentError("$(stringName).Interphase.$fd must be finite and $bound."))
                end
                am_params[Symbol(fd)] = value
            end
            # The fraction of the lithium inserted into the particles that the interphase consumes besides its growth
            # (`sei_consumption`); none without the key.
            lithiation_loss = get(inputparams_electrode["Interphase"], "LithiationLossFraction", 0.0)
            lithiation_loss isa Real && isfinite(lithiation_loss) && lithiation_loss >= 0 ||
                throw(ArgumentError("$(stringName).Interphase.LithiationLossFraction must be finite and nonnegative."))
            am_params[:LithiationLossFraction] = lithiation_loss
            # A loss at a stage step of the particle surface (`sei_consumption`), with the keys StepLossCenter and
            # StepLossWidth (surface stoichiometry; StepLossWidthAbove and StepLossWidthBelow replace it on either side
            # of the centre), StepLossRate [mol/(m^2 s)], StepLossLithiationFraction, and StepLossReferenceRate
            # [mol/(m^2 s)], the intercalation rate at which the loss has fallen to 1/e (none without the key).
            interphase = inputparams_electrode["Interphase"]
            if haskey(interphase, "StepLossRate") || haskey(interphase, "StepLossLithiationFraction")
                center = interphase["StepLossCenter"]
                width = get(interphase, "StepLossWidth", nothing)
                width_above = get(interphase, "StepLossWidthAbove", width)
                width_below = get(interphase, "StepLossWidthBelow", width)
                rate = get(interphase, "StepLossRate", 0.0)
                fraction = get(interphase, "StepLossLithiationFraction", 0.0)
                reference_rate = get(interphase, "StepLossReferenceRate", Inf)
                reference_rate isa Real && reference_rate > 0 ||
                    throw(ArgumentError("$(stringName).Interphase.StepLossReferenceRate must be positive."))
                0 < center < 1 || throw(ArgumentError("$(stringName).Interphase.StepLossCenter must lie in (0, 1)."))
                all(w -> w isa Real && w > 0, (width_above, width_below)) ||
                    throw(ArgumentError("$(stringName).Interphase.StepLossWidth (or StepLossWidthAbove and StepLossWidthBelow) must be positive."))
                all(v -> v isa Real && isfinite(v) && v >= 0, (rate, fraction)) ||
                    throw(ArgumentError("$(stringName).Interphase.StepLossRate and StepLossLithiationFraction must be finite and nonnegative."))
                am_params[:StepLoss] = (;
                    center = Float64(center), width_above = Float64(width_above), width_below = Float64(width_below),
                    rate = Float64(rate), lithiation_fraction = Float64(fraction), reference_rate = Float64(reference_rate),
                )
            end
        else
            label = nothing
        end

        sys_am = ActiveMaterialP2D(am_params, rp, N; label = label)
    else
        sys_am = ActiveMaterialNoParticleDiffusion(am_params)
    end

    grid = grids["$(stringName)ActiveMaterial"]
    coupling = couplings["$(stringName)ActiveMaterial"]

    boundary = nothing
    if !haskey(model.settings, "CurrentCollectors") && name == :NegativeElectrodeActiveMaterial
        addDirichlet = true
        boundary = coupling["External"]
    else
        addDirichlet = false
        boundary = nothing
    end

    model_am = setup_component(
        grid,
        sys_am;
        dirichletBoundary = boundary,
        flow_discretization = input.model_settings["PotentialFlowDiscretization"],
    )
    if hysteresis
        add_ocp_hysteresis!(model_am)
    end

    return model_am

end

function compute_effective_thermal_conductivity(comodel, coinputparams)

    # Compute effective thermal conductivity for the coating

    am = "ActiveMaterial"
    bd = "Binder"
    ad = "ConductiveAdditive"

    compnames = [am, bd, ad]

    thermal_conductivity = 0.0

    volume_fractions = comodel[:volume_fractions]

    for icomp in eachindex(compnames)
        compname = compnames[icomp]
        component_volume_fraction = volume_fractions[icomp]

        thermal_conductivity += component_volume_fraction * coinputparams[compname]["ThermalConductivity"]
    end

    coating_volume_fraction = comodel[:volume_fraction]
    bg = coinputparams["Coating"]["BruggemanCoefficient"]

    effective_thermal_conductivity = (coating_volume_fraction^bg) * thermal_conductivity

    return effective_thermal_conductivity

end

function compute_effective_heat_capacity(comodel, coinputparams)

    # Compute volumetric heat capacity for the porous coating.
    # effective_density is the bulk coating density [kg/m^3], so multiplying it by the
    # mixture specific heat [J/kg/K] yields a volumetric quantity [J/m^3/K].

    am = "ActiveMaterial"
    bd = "Binder"
    ad = "ConductiveAdditive"

    compnames = [am, bd, ad]

    specific_heat_capacity = 0.0

    for icomp in eachindex(compnames)
        compname = compnames[icomp]
        specific_heat_capacity += coinputparams[compname]["MassFraction"] * coinputparams[compname]["SpecificHeatCapacity"]
    end

    effective_heat_capacity = comodel[:volume_fraction] * comodel[:effective_density] * specific_heat_capacity

    return effective_heat_capacity

end

function compute_effective_electronic_conductivity(comodel, coinputparams)

    # Compute effective conductivity for the coating

    # First we compute the intrinsic conductivity as volume weight average of the subcomponents
    am = "ActiveMaterial"
    bd = "Binder"
    ad = "ConductiveAdditive"

    compnames = [am, bd, ad]

    vfs = comodel.system.params[:volume_fractions]
    kappa = 0
    for icomp in eachindex(compnames)
        compname = compnames[icomp]
        vf = vfs[icomp]
        kappa += vf * coinputparams[compname]["ElectronicConductivity"]
    end

    vf = comodel.system.params[:volume_fraction]
    bg = coinputparams["Coating"]["BruggemanCoefficient"]

    kappaeff = (vf^bg) * kappa

    return kappaeff

end

function set_parameters(
        model::IntercalationBattery, input,
    )
    multimodel = model.multimodel
    cycling_protocol = input.cycling_protocol
    cell_parameters = input.cell_parameters

    parameters = Dict{Symbol, Any}()

    refT = get(cell_parameters["Cell"], "ReferenceTemperature", DEFAULT_REFERENCE_TEMPERATURE)
    T = get(cycling_protocol, "InitialTemperature", refT)

    if haskey(model.settings, "CurrentCollectors")

        #######################################
        # Negative current collector (if any) #
        #######################################

        prm_necc = Dict{Symbol, Any}()
        inputparams_necc = cell_parameters["NegativeElectrode"]["CurrentCollector"]
        prm_necc[:ElectronicConductivity] = inputparams_necc["ElectronicConductivity"]

        parameters[:NegativeElectrodeCurrentCollector] = setup_parameters(multimodel[:NegativeElectrodeCurrentCollector], prm_necc)

    end

    ############################
    # Negative active material #
    ############################

    prm_neam = Dict{Symbol, Any}()
    inputparams_neam = cell_parameters["NegativeElectrode"]["ActiveMaterial"]

    prm_neam[:ElectronicConductivity] = compute_effective_electronic_conductivity(multimodel[:NegativeElectrodeActiveMaterial], cell_parameters["NegativeElectrode"])
    prm_neam[:Temperature] = T

    if discretisation_type(multimodel[:NegativeElectrodeActiveMaterial]) == :P2Ddiscretization
        # nothing to do
    else
        @assert discretisation_type(multimodel[:NegativeElectrodeActiveMaterial]) == :NoParticleDiffusion
        prm_neam[:Diffusivity] = inputparams_neam["DiffusionCoefficient"]
    end


    parameters[:NegativeElectrodeActiveMaterial] = setup_parameters(multimodel[:NegativeElectrodeActiveMaterial], prm_neam)

    ###############
    # Electrolyte #
    ###############

    prm_elyte = Dict{Symbol, Any}()
    prm_elyte[:Temperature] = T
    prm_elyte[:BruggemanCoefficient] = multimodel[:Electrolyte].domain.representation[:bruggemanCoefficient]


    parameters[:Electrolyte] = setup_parameters(multimodel[:Electrolyte], prm_elyte)

    ############################
    # Positive active material #
    ############################

    prm_peam = Dict{Symbol, Any}()
    inputparams_peam = cell_parameters["PositiveElectrode"]["ActiveMaterial"]

    prm_peam[:ElectronicConductivity] = compute_effective_electronic_conductivity(multimodel[:PositiveElectrodeActiveMaterial], cell_parameters["PositiveElectrode"])
    prm_peam[:Temperature] = T

    if discretisation_type(multimodel[:PositiveElectrodeActiveMaterial]) == :P2Ddiscretization
        # nothing to do
    else
        @assert discretisation_type(multimodel[:PositiveElectrodeActiveMaterial]) == :NoParticleDiffusion
        prm_peam[:Diffusivity] = inputparams_peam["DiffusionCoefficient"]
    end

    parameters[:PositiveElectrodeActiveMaterial] = setup_parameters(multimodel[:PositiveElectrodeActiveMaterial], prm_peam)

    if haskey(model.settings, "CurrentCollectors")

        #######################################
        # Positive current collector (if any) #
        #######################################

        prm_pecc = Dict{Symbol, Any}()
        inputparams_pecc = cell_parameters["PositiveElectrode"]["CurrentCollector"]
        prm_pecc[:ElectronicConductivity] = inputparams_pecc["ElectronicConductivity"]


        parameters[:PositiveElectrodeCurrentCollector] = setup_parameters(multimodel[:PositiveElectrodeCurrentCollector], prm_pecc)
    end

    if haskey(model.settings, "ThermalModel") && model.settings["ThermalModel"] == "Coupled"
        prm_thermal = Dict{Symbol, Any}()
        thermal_sys = multimodel[:ThermalModel].system.params
        prm_thermal[:BoundaryTemperature] = thermal_sys[:BoundaryTemperature]
        prm_thermal[:SurfaceHeatTransferCoefficient] = thermal_sys[:SurfaceHeatTransferCoefficient]
        prm_thermal[:EffectiveVolumetricHeatCapacity] = thermal_sys[:EffectiveVolumetricHeatCapacity]
        prm_thermal[:EffectiveThermalConductivity] = thermal_sys[:EffectiveThermalConductivity]
        parameters[:ThermalModel] = setup_parameters(multimodel[:ThermalModel], prm_thermal)
    end

    ###########
    # Control #
    ###########

    prm_control = Dict{Symbol, Any}()

    protocol = cycling_protocol["Protocol"]

    if protocol == "CC"
        if cycling_protocol["TotalNumberOfCycles"] == 0
            if cycling_protocol["InitialControl"] == "discharging"

                cap = computeCellCapacity(multimodel)
                con = Constants()

                DRate = cycling_protocol["DRate"]

                prm_control[:ImaxDischarge] = (cap / con.hour) * DRate


                parameters[:Control] = setup_parameters(multimodel[:Control], prm_control)
            else
                cap = computeCellCapacity(multimodel)
                con = Constants()

                CRate = cycling_protocol["CRate"]

                prm_control[:ImaxCharge] = (cap / con.hour) * CRate

                parameters[:Control] = setup_parameters(multimodel[:Control], prm_control)
            end

        else

            cap = computeCellCapacity(multimodel)
            con = Constants()

            DRate = cycling_protocol["DRate"]
            CRate = cycling_protocol["CRate"]
            prm_control[:ImaxDischarge] = (cap / con.hour) * DRate
            prm_control[:ImaxCharge] = (cap / con.hour) * CRate

            parameters[:Control] = setup_parameters(multimodel[:Control], prm_control)
        end


    elseif protocol == "Function"
        cap = computeCellCapacity(multimodel)
        con = Constants()
        parameters[:Control] = setup_parameters(multimodel[:Control])

    elseif protocol == "CCCV"

        cap = computeCellCapacity(multimodel)
        con = Constants()

        DRate = cycling_protocol["DRate"]
        CRate = cycling_protocol["CRate"]
        prm_control[:ImaxDischarge] = (cap / con.hour) * DRate
        prm_control[:ImaxCharge] = (cap / con.hour) * CRate

        parameters[:Control] = setup_parameters(multimodel[:Control], prm_control)

    elseif protocol == "InputCurrentSeries"

        parameters[:Control] = setup_parameters(multimodel[:Control])

    elseif protocol == "Rest"

        parameters[:Control] = setup_parameters(multimodel[:Control])

    elseif protocol == "Sequence"

        con = Constants()
        cap = get_sequence_rate_capacity(cycling_protocol, computeCellCapacity(multimodel), con)

        ImaxDischarge = 0.0
        ImaxCharge = 0.0

        for step in cycling_protocol["Steps"]
            if step["Protocol"] == "CC" || step["Protocol"] == "CCCV"
                ImaxDischarge = max(ImaxDischarge, (cap / con.hour) * get(step, "DRate", 0.0))
                ImaxCharge = max(ImaxCharge, (cap / con.hour) * get(step, "CRate", 0.0))
            end
        end

        prm_control[:ImaxDischarge] = ImaxDischarge
        prm_control[:ImaxCharge] = ImaxCharge

        parameters[:Control] = setup_parameters(multimodel[:Control], prm_control)

    else
        error("control policy $controlPolicy not recognized")
    end

    return parameters

end


##################
# Setup coupling #
##################

function setup_coupling_cross_terms!(
        model::IntercalationBattery,
        parameters::Dict{Symbol, <:Any},
        couplings,
    )

    multimodel = model.multimodel

    stringNames = Dict(
        :NegativeElectrodeCurrentCollector => "NegativeElectrodeCurrentCollector",
        :NegativeElectrodeActiveMaterial => "NegativeElectrodeActiveMaterial",
        :PositiveElectrodeActiveMaterial => "PositiveElectrodeActiveMaterial",
        :PositiveElectrodeCurrentCollector => "PositiveElectrodeCurrentCollector"
    )

    #################################
    # Setup coupling NeAm <-> Elyte #
    #################################

    srange = collect(couplings["NegativeElectrodeActiveMaterial"]["Electrolyte"]["cells"])
    trange = collect(couplings["Electrolyte"]["NegativeElectrodeActiveMaterial"]["cells"]) # electrolyte (negative side)

    if discretisation_type(multimodel[:NegativeElectrodeActiveMaterial]) == :P2Ddiscretization

        ct = ButlerVolmerActmatToElyteCT(trange, srange)
        ct_pair = setup_cross_term(ct, target = :Electrolyte, source = :NegativeElectrodeActiveMaterial, equation = :charge_conservation)
        add_cross_term!(multimodel, ct_pair)
        ct_pair = setup_cross_term(ct, target = :Electrolyte, source = :NegativeElectrodeActiveMaterial, equation = :mass_conservation)
        add_cross_term!(multimodel, ct_pair)

        ct = ButlerVolmerElyteToActmatCT(srange, trange)
        ct_pair = setup_cross_term(ct, target = :NegativeElectrodeActiveMaterial, source = :Electrolyte, equation = :charge_conservation)
        add_cross_term!(multimodel, ct_pair)
        ct_pair = setup_cross_term(ct, target = :NegativeElectrodeActiveMaterial, source = :Electrolyte, equation = :solid_diffusion_bc)
        add_cross_term!(multimodel, ct_pair)

        if multimodel[:NegativeElectrodeActiveMaterial] isa SEImodel
            ct_pair = setup_cross_term(ct, target = :NegativeElectrodeActiveMaterial, source = :Electrolyte, equation = :sei_mass_cons)
            add_cross_term!(multimodel, ct_pair)
            ct_pair = setup_cross_term(ct, target = :NegativeElectrodeActiveMaterial, source = :Electrolyte, equation = :sei_voltage_drop)
            add_cross_term!(multimodel, ct_pair)
        end

    else

        @assert discretisation_type(multimodel[:NegativeElectrodeActiveMaterial]) == :NoParticleDiffusion

        ct = ButlerVolmerInterfaceFluxCT(trange, srange)
        ct_pair = setup_cross_term(ct, target = :Electrolyte, source = :NegativeElectrodeActiveMaterial, equation = :charge_conservation)
        add_cross_term!(multimodel, ct_pair)
        ct_pair = setup_cross_term(ct, target = :Electrolyte, source = :NegativeElectrodeActiveMaterial, equation = :mass_conservation)
        add_cross_term!(multimodel, ct_pair)

    end

    #################################
    # setup coupling Elyte <-> PeAm #
    #################################

    srange = collect(couplings["PositiveElectrodeActiveMaterial"]["Electrolyte"]["cells"])
    trange = collect(couplings["Electrolyte"]["PositiveElectrodeActiveMaterial"]["cells"])

    if discretisation_type(multimodel[:PositiveElectrodeActiveMaterial]) == :P2Ddiscretization

        ct = ButlerVolmerActmatToElyteCT(trange, srange)
        ct_pair = setup_cross_term(ct, target = :Electrolyte, source = :PositiveElectrodeActiveMaterial, equation = :charge_conservation)
        add_cross_term!(multimodel, ct_pair)
        ct_pair = setup_cross_term(ct, target = :Electrolyte, source = :PositiveElectrodeActiveMaterial, equation = :mass_conservation)
        add_cross_term!(multimodel, ct_pair)

        ct = ButlerVolmerElyteToActmatCT(srange, trange)
        ct_pair = setup_cross_term(ct, target = :PositiveElectrodeActiveMaterial, source = :Electrolyte, equation = :charge_conservation)
        add_cross_term!(multimodel, ct_pair)
        ct_pair = setup_cross_term(ct, target = :PositiveElectrodeActiveMaterial, source = :Electrolyte, equation = :solid_diffusion_bc)
        add_cross_term!(multimodel, ct_pair)

    else

        @assert discretisation_type(multimodel[:PositiveElectrodeActiveMaterial]) == :NoParticleDiffusion

        ct = ButlerVolmerInterfaceFluxCT(trange, srange)
        ct_pair = setup_cross_term(ct, target = :Electrolyte, source = :PositiveElectrodeActiveMaterial, equation = :charge_conservation)
        add_cross_term!(multimodel, ct_pair)
        ct_pair = setup_cross_term(ct, target = :Electrolyte, source = :PositiveElectrodeActiveMaterial, equation = :mass_conservation)
        add_cross_term!(multimodel, ct_pair)

    end

    if haskey(model.settings, "CurrentCollectors")

        ################################
        # Setup coupling NeCc <-> NeAm #
        ################################

        #Ncc  = geomparams[:NegativeElectrodeCurrentCollector][:N]

        srange_cells = collect(couplings["NegativeElectrodeCurrentCollector"]["NegativeElectrodeActiveMaterial"]["cells"])
        trange_cells = collect(couplings["NegativeElectrodeActiveMaterial"]["NegativeElectrodeCurrentCollector"]["cells"])

        srange_faces = collect(couplings["NegativeElectrodeCurrentCollector"]["NegativeElectrodeActiveMaterial"]["faces"])
        trange_faces = collect(couplings["NegativeElectrodeActiveMaterial"]["NegativeElectrodeCurrentCollector"]["faces"])

        msource = multimodel[:NegativeElectrodeCurrentCollector]
        mtarget = multimodel[:NegativeElectrodeActiveMaterial]

        psource = parameters[:NegativeElectrodeCurrentCollector]
        ptarget = parameters[:NegativeElectrodeActiveMaterial]

        # Here, the indexing in BoundaryFaces is used
        couplingfaces = Array{Int64}(undef, size(srange_faces, 1), 2)
        couplingfaces[:, 1] = srange_faces
        couplingfaces[:, 2] = trange_faces

        couplingcells = Array{Int64}(undef, size(srange_faces, 1), 2)
        couplingcells[:, 1] = srange_cells
        couplingcells[:, 2] = trange_cells

        trans = getTrans(
            msource, mtarget,
            couplingfaces,
            couplingcells,
            psource, ptarget,
            :ElectronicConductivity
        )
        @assert size(trans, 1) == size(srange_cells, 1)
        ct = TPFAInterfaceFluxCT(trange_cells, srange_cells, trans)
        ct_pair = setup_cross_term(ct, target = :NegativeElectrodeActiveMaterial, source = :NegativeElectrodeCurrentCollector, equation = :charge_conservation)
        add_cross_term!(multimodel, ct_pair)
        ct = TPFAInterfaceFluxCT(srange_cells, trange_cells, trans)
        ct_pair = setup_cross_term(ct, target = :NegativeElectrodeCurrentCollector, source = :NegativeElectrodeActiveMaterial, equation = :charge_conservation)
        add_cross_term!(multimodel, ct_pair)

        ################################
        # setup coupling PeCc <-> PeAm #
        ################################

        #Npam  = geomparams[:PositiveElectrodeActiveMaterial][:N]

        srange_cells = collect(couplings["PositiveElectrodeCurrentCollector"]["PositiveElectrodeActiveMaterial"]["cells"])
        trange_cells = collect(couplings["PositiveElectrodeActiveMaterial"]["PositiveElectrodeCurrentCollector"]["cells"])

        srange_faces = collect(couplings["PositiveElectrodeCurrentCollector"]["PositiveElectrodeActiveMaterial"]["faces"])
        trange_faces = collect(couplings["PositiveElectrodeActiveMaterial"]["PositiveElectrodeCurrentCollector"]["faces"])

        msource = multimodel[:PositiveElectrodeCurrentCollector]
        mtarget = multimodel[:PositiveElectrodeActiveMaterial]

        psource = parameters[:PositiveElectrodeCurrentCollector]
        ptarget = parameters[:PositiveElectrodeActiveMaterial]

        # Here, the indexing in BoundaryFaces is used
        couplingfaces = Array{Int64}(undef, size(srange_faces, 1), 2)
        couplingfaces[:, 1] = srange_faces
        couplingfaces[:, 2] = trange_faces


        couplingcells = Array{Int64}(undef, size(srange_faces, 1), 2)
        couplingcells[:, 1] = srange_cells
        couplingcells[:, 2] = trange_cells

        trans = getTrans(
            msource, mtarget,
            couplingfaces,
            couplingcells,
            psource, ptarget,
            :ElectronicConductivity
        )
        @assert size(trans, 1) == size(srange_cells, 1)
        ct = TPFAInterfaceFluxCT(trange_cells, srange_cells, trans)
        ct_pair = setup_cross_term(ct, target = :PositiveElectrodeActiveMaterial, source = :PositiveElectrodeCurrentCollector, equation = :charge_conservation)
        add_cross_term!(multimodel, ct_pair)

        ct = TPFAInterfaceFluxCT(srange_cells, trange_cells, trans)
        ct_pair = setup_cross_term(ct, target = :PositiveElectrodeCurrentCollector, source = :PositiveElectrodeActiveMaterial, equation = :charge_conservation)
        add_cross_term!(multimodel, ct_pair)

    end

    ########################################
    # setup coupling PeCc/NeAm <-> control #
    ########################################

    if haskey(model.settings, "CurrentCollectors")
        controlComp = :PositiveElectrodeCurrentCollector
    else
        controlComp = :PositiveElectrodeActiveMaterial
    end

    stringControlComp = stringNames[controlComp]

    trange = couplings[stringControlComp]["External"]["cells"]
    srange = Int64.(ones(size(trange)))

    msource = multimodel[controlComp]
    mparameters = parameters[controlComp]

    # Here the indexing in BoundaryFaces in used
    couplingfaces = couplings[stringControlComp]["External"]["boundaryfaces"]
    couplingcells = trange
    trans = getHalfTrans(msource, couplingfaces, couplingcells, mparameters, :ElectronicConductivity)

    ct = TPFAInterfaceFluxCT(trange, srange, trans)
    ct_pair = setup_cross_term(ct, target = controlComp, source = :Control, equation = :charge_conservation)
    add_cross_term!(multimodel, ct_pair)

    ct = AccumulatorInterfaceFluxCT(1, trange, trans)
    ct_pair = setup_cross_term(ct, target = :Control, source = controlComp, equation = :charge_conservation)
    add_cross_term!(multimodel, ct_pair)

    ct1 = AccumulatorInterfaceFluxCT(1, trange, trans * 0.0)
    ct1_pair = setup_cross_term(ct1, target = :Control, source = controlComp, equation = :control)
    return add_cross_term!(multimodel, ct1_pair)


end


function setup_initial_state(input, model::IntercalationBattery)

    if hasproperty(input, :initial_state) && !isnothing(input.initial_state)
        # Copy to keep the physical state
        state = deepcopy(input.initial_state)
        # A report endpoint may contain earlier adaptive substeps. They belong to the
        # previous run and must not precede the reset clock in the new initial state.
        pop!(state, :substates, nothing)

        # Restart the protocol clock. Input-current continuation also needs the
        # previous CC/CV mode because voltage-limit hysteresis depends on it, so only
        # its time is reset. Other controllers restart from the protocol's fresh
        # controller, which also covers controllers whose fields cannot be zeroed.
        if haskey(state, :Control)
            ctrl = state[:Control]
            controller = get(ctrl, :Controller, nothing)
            if controller isa InputCurrentController
                controller.time = zero(controller.time)
                ctrl[:Current] = [getInitCurrent(model.multimodel[:Control])]
            else
                fresh_input = merge(input, (; initial_state = nothing))
                fresh_state = setup_initial_state(fresh_input, model)
                ctrl[:Controller] = deepcopy(fresh_state[:Control][:Controller])
                ctrl[:Current] = deepcopy(fresh_state[:Control][:Current])
            end
        end

        # Ordinary output omits secondary fields needed by the simulator. Allocate
        # them through the normal initializer, keeping the controller set above.
        initialized_state = setup_state(model.multimodel, state)
        if haskey(state, :Control) && haskey(state[:Control], :Controller)
            initialized_state[:Control][:Controller] = state[:Control][:Controller]
        end
        return initialized_state
    end

    multimodel = model.multimodel

    include_cc = haskey(model.settings, "CurrentCollectors")

    refT = get(input.cell_parameters["Cell"], "ReferenceTemperature", DEFAULT_REFERENCE_TEMPERATURE)
    T = get(input.cycling_protocol, "InitialTemperature", refT)
    SOC_init = input.cycling_protocol["InitialStateOfCharge"]

    function setup_init_am(name, multimodel)

        theta0 = multimodel[name].system[:theta0]
        theta100 = multimodel[name].system[:theta100]
        cmax = multimodel[name].system[:maximum_concentration]
        N = multimodel[name].system.discretization[:N]
        refT = multimodel[name].system.params[:reference_temperature]

        theta = SOC_init * (theta100 - theta0) + theta0
        c = theta * cmax
        SOC = SOC_init
        nc = count_entities(multimodel[name].data_domain, Cells())
        init = Dict()
        init[:SurfaceConcentration] = fill(c, nc)
        init[:ParticleConcentration] = fill(c, N, nc)

        if multimodel[name] isa SEImodel
            init[:NormalizedSEIThickness] = ones(nc)
            init[:NormalizedSEIVoltageDrop] = zeros(nc)
        end

        system = multimodel[name].system
        if has_ocp_hysteresis(system)
            # Defaults to 0, the mean of the two branches, as in PyBaMM.
            h0 = float(get(input.cycling_protocol, "InitialHysteresisState" * replace(string(name), "ActiveMaterial" => ""), 0.0))
            init[:HysteresisState] = fill(h0, nc)
            OCP = hysteretic_ocp(system.params, c, T, h0)
        else
            OCP = evaluate_ocp_function(system[:ocp_func], system.params[:ocp_func_type], c, T, refT, cmax)
        end

        if multimodel[name].system.params[:include_entropy_change]
            if multimodel[name].system.params[:entropy_change_func_type] == :interpolator
                entropyChange = multimodel[name].system[:entropy_change_func](c / cmax)
            elseif multimodel[name].system.params[:entropy_change_func_type] == :function || multimodel[name].system.params[:entropy_change_func_type] == :expression
                entropyChange = multimodel[name].system[:entropy_change_func](c, cmax)
            elseif multimodel[name].system.params[:entropy_change_func_type] == :constant
                entropyChange = multimodel[name].system[:entropy_change_func]
            else
                error("not cover")
            end
            OCP = OCP + entropyChange * (T - refT)
        end

        return (init, nc, OCP)

    end

    function setup_current_collector(name, phi, multimodel)
        nc = count_entities(multimodel[name].data_domain, Cells())
        init = Dict()
        if phi isa Int
            phi = convert(Float64, phi)
        end
        init[:ElectricPotential] = fill(phi, nc)
        return init
    end

    initState = Dict()

    # Setup initial state in negative active material

    init, nc, negOCP = setup_init_am(:NegativeElectrodeActiveMaterial, multimodel)
    init[:ElectricPotential] = zeros(typeof(negOCP), nc)
    initState[:NegativeElectrodeActiveMaterial] = init

    # Setup initial state in electrolyte

    nc = count_entities(multimodel[:Electrolyte].data_domain, Cells())

    init = Dict()
    init[:ElectrolyteConcentration] = input.cell_parameters["Electrolyte"]["Concentration"] * ones(nc)
    init[:ElectricPotential] = fill(-negOCP, nc)

    initState[:Electrolyte] = init

    # Setup initial state in positive active material

    init, nc, posOCP = setup_init_am(:PositiveElectrodeActiveMaterial, multimodel)
    init[:ElectricPotential] = fill(posOCP - negOCP, nc)

    initState[:PositiveElectrodeActiveMaterial] = init

    if include_cc
        # Setup negative current collector
        initState[:NegativeElectrodeCurrentCollector] = setup_current_collector(:NegativeElectrodeCurrentCollector, 0, multimodel)
        # Setup positive current collector
        initState[:PositiveElectrodeCurrentCollector] = setup_current_collector(:PositiveElectrodeCurrentCollector, posOCP - negOCP, multimodel)
    end

    if haskey(model.settings, "ThermalModel") && model.settings["ThermalModel"] == "Coupled"
        nc = count_entities(multimodel[:ThermalModel].data_domain, Cells())
        initState[:ThermalModel] = Dict(:Temperature => fill(T, nc))
    end

    init = Dict()
    init[:ElectricPotential] = posOCP - negOCP
    init[:Current] = getInitCurrent(multimodel[:Control])

    initState[:Control] = init

    initState = setup_state(multimodel, initState)

    return initState

end
