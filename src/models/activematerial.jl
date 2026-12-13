export ActiveMaterial, ActiveMaterialModel, SolidMassCons, NoParticleDiffusion

## The parameter for the active material are stored in a dictionnary
const ActiveMaterialParameters = JutulStorage

abstract type SolidDiffusionDiscretization end

# Mutable so that models refer to the discretization data (about 0.6 KB of static arrays)
# instead of storing it inline: every dynamically dispatched call that passes a model
# copies the model to the heap
mutable struct P2Ddiscretization{T} <: SolidDiffusionDiscretization
    const data::T
    # At the moment the following keys are included :
    # N::Integer                   # Discretization size for solid diffusion
    # rp::Real                     # Particle radius
    # hT::Vector{Float64}(N + 1)   # vector of coefficients for harmonic average (half-transmissibility for spherical coordinate)
    # v::Vector{Float64}           # vector of volumes (volume of spherical layer)
    # div::Vector{Vector{Float64}} # Helping structure to compute divergence operator for particle diffusion
    # D::Real diffusion coefficient
end

struct NoParticleDiffusion <: SolidDiffusionDiscretization end

abstract type AbstractActiveMaterial{label} <: BattMoSystem end

activematerial_label(::AbstractActiveMaterial{label}) where {label} = label

struct ActiveMaterial{label, D, T, Di} <: AbstractActiveMaterial{label} where {D <: SolidDiffusionDiscretization, T <: ActiveMaterialParameters, Di <: AbstractDict}
    params::T
    # At the moment the following keys are include
    # - diffusion_coef_func::F where {F <: Function}
    # - charge_transfer_coefficient::Real
    # - maximum_concentration::Real
    # - n_charge_carriers::Integer
    # - ocp_func::F where {F <: Function}
    # - ocp_funcdata
    # - ocp_funcexp
    # - reaction_rate_constant_func::F where {F <: Function}
    # - theta0::Real
    # - theta100::Real
    # - volume_fraction::Real
    # - volume_fractions::Vector{Real}
    # - volumetric_surface_area::Real
    # - effective_density::Real
    #
    # If SEI layer is present, we have the following in addition
    # - SEIThicknessInitial
    # - SEIVoltageDropRef
    # - SEIThicknessRef
    # - SEIstoichiometryCoefficient
    # - SEImolarVolume
    # - SEIelectronicDiffusionCoefficient
    # - SEIinterstitialConcentration
    # - SEIionicConductivity

    discretization::D

    scalings::Di

end

const ActiveMaterialP2D{label, D, T, Di} = ActiveMaterial{label, D, T, Di}
const ActiveMaterialNoParticleDiffusion{T} = ActiveMaterial{nothing, NoParticleDiffusion, T}

struct OpenCircuitPotential <: ScalarVariable end
struct EntropyChange <: ScalarVariable end # entropy change
struct DiffusionCoefficient <: ScalarVariable end
struct ReactionRateConstant <: ScalarVariable end
# Factors on the diffusion coefficient and the reaction rate constant of each cell, 1 unless set: they let parts of an
# electrode have slower particles than the rest.
struct DiffusionCoefficientFactor <: ScalarVariable end
struct ReactionRateConstantFactor <: ScalarVariable end
Jutul.default_parameter_values(d::DataDomain, model, ::DiffusionCoefficientFactor, symb) = ones(Jutul.number_of_cells(d))
Jutul.default_parameter_values(d::DataDomain, model, ::ReactionRateConstantFactor, symb) = ones(Jutul.number_of_cells(d))
struct ParticleConcentration <: VectorVariables end # particle concentrations in p2d model
struct SurfaceConcentration <: ScalarVariable end # surface variable in p2d model
struct SolidDiffFlux <: VectorVariables end # flux in P2D model


Jutul.minimum_value(::ParticleConcentration) = 0.0
Jutul.minimum_value(::SurfaceConcentration) = 0.0

struct SolidMassCons <: JutulEquation end
Jutul.local_discretization(::SolidMassCons, i) = nothing

struct SolidDiffusionBc <: JutulEquation end
Jutul.local_discretization(::SolidDiffusionBc, i) = nothing

const ActiveMaterialModel = SimulationModel{O, S} where {O <: JutulDomain, S <: ActiveMaterial}

## Create ActiveMaterial with full p2d solid diffusion
# The solid diffusion coefficient is not part of the discretization: it is the secondary
# variable DiffusionCoefficient, which depends on concentration and temperature
function ActiveMaterialP2D(params::ActiveMaterialParameters, rp, N, scalings = Dict(); label::Union{Nothing, Symbol} = nothing)
    data = setupSolidDiffusionDiscretization(rp, N)
    discretization = P2Ddiscretization(data)
    params = convert_to_immutable_storage(params)
    return ActiveMaterialP2D{label, typeof(discretization), typeof(params), typeof(scalings)}(params, discretization, scalings)
end

## Create ActiveMaterial with no solid diffusion
function ActiveMaterialNoParticleDiffusion(params::ActiveMaterialParameters, scalings = Dict())
    discretization = NoParticleDiffusion()
    params = convert_to_immutable_storage(params)
    return ActiveMaterialNoParticleDiffusion{NoParticleDiffusion, typeof(params), typeof(scalings)}(params, discretization, scalings)
end


###########################
# Setup functions for P2D #
###########################

function Base.getindex(disc::P2Ddiscretization, key::Symbol)
    return disc.data[key]
end

function discretisation_type(system::ActiveMaterialP2D)
    return :P2Ddiscretization
end

function discretisation_type(system::ActiveMaterialNoParticleDiffusion)
    return :NoParticleDiffusion
end

function discretisation_type(model::ActiveMaterialModel)
    return discretisation_type(model.system)
end

function solid_diffusion_discretization_number(system::ActiveMaterialP2D)
    return system.discretization[:N]
end

function maximum_concentration(system::ActiveMaterial)
    # used in convergence criteria
    return system.params[:maximum_concentration]
end

function setupSolidDiffusionDiscretization(rp, N)
    rp = float(rp)
    T = typeof(rp)

    N = Int64(N)

    hT = zeros(T, N + 1)
    vols = zeros(T, N)

    dr = rp / N
    rc = [dr * (i - 1 / 2) for i in 1:N]
    rf = [dr * i for i in 0:(N + 1)]

    for i in 1:N
        vols[i] = 4 * pi / 3 * (rf[i + 1]^3 - rf[i]^3)
    end

    for i in 1:(N + 1)
        hT[i] = (4 * pi * rf[i]^2 / (dr / 2))
    end

    div = Vector{Tuple{Int64, Int64, Int64}}(undef, 2 * (N - 1))

    k = 1
    for j in 1:(N - 1)
        div[k] = (j, j, 1)
        k += 1
        div[k] = (j + 1, j, -1)
        k += 1
    end
    hT = SVector(hT...)
    div = SVector(div...)
    vols = SVector(vols...)

    data = Dict(
        :N => N,
        :rp => rp,
        :hT => hT,
        :vols => vols,
        :div => div,
    )
    # Convert to concrete type
    return NamedTuple(pairs(data))
end

#################################################################################
# setup case with full P2d discretization : variables and equations declaration #
#################################################################################

function Jutul.select_primary_variables!(
        S,
        system::ActiveMaterialP2D,
        model::SimulationModel,
    )
    S[:ElectricPotential] = ElectricPotential()
    S[:ParticleConcentration] = ParticleConcentration()
    return S[:SurfaceConcentration] = SurfaceConcentration()

end

function Jutul.degrees_of_freedom_per_entity(
        model::ActiveMaterialModel,
        ::ParticleConcentration,
    )
    return solid_diffusion_discretization_number(model.system)
end

function Jutul.degrees_of_freedom_per_entity(
        model::ActiveMaterialModel,
        ::SolidDiffFlux,
    )
    return solid_diffusion_discretization_number(model.system) - 1
end

function Jutul.select_parameters!(
        S,
        system::ActiveMaterialP2D,
        model::SimulationModel,
    )

    S[:Temperature] = Temperature()
    S[:ElectronicConductivity] = ElectronicConductivity()
    S[:VolumeFraction] = VolumeFraction()
    S[:DiffusionCoefficientFactor] = DiffusionCoefficientFactor()
    S[:ReactionRateConstantFactor] = ReactionRateConstantFactor()

    return if Jutul.hasentity(model.data_domain, BoundaryDirichletFaces())
        S[:BoundaryVoltage] = BoundaryPotential(:ElectricPotential)
    end

end

function Jutul.select_secondary_variables!(
        S,
        system::ActiveMaterialP2D,
        model::SimulationModel,
    )
    S[:Charge] = Charge()
    S[:OpenCircuitPotential] = OpenCircuitPotential()
    S[:EntropyChange] = EntropyChange()
    S[:ReactionRateConstant] = ReactionRateConstant()
    S[:SolidDiffFlux] = SolidDiffFlux()
    return S[:DiffusionCoefficient] = DiffusionCoefficient()

end


function Jutul.select_equations!(
        eqs,
        system::ActiveMaterialP2D,
        model::SimulationModel,
    )

    disc = model.domain.discretizations.flow
    eqs[:charge_conservation] = ConservationLaw(disc, :Charge)
    eqs[:mass_conservation] = SolidMassCons()
    return eqs[:solid_diffusion_bc] = SolidDiffusionBc()

end


# Jutul.number_of_equations_per_entity(model::ActiveMaterialModel, ::SolidDiffusionBc) = 1

function Jutul.number_of_equations_per_entity(model::ActiveMaterialModel, ::SolidMassCons)

    return solid_diffusion_discretization_number(model.system)

end

function Jutul.select_minimum_output_variables!(
        out,
        system::ActiveMaterialP2D,
        model::SimulationModel,
    )
    push!(out, :Charge)
    push!(out, :OpenCircuitPotential)
    push!(out, :Temperature)
    push!(out, :ReactionRateConstant)
    push!(out, :ElectricPotential)
    return push!(out, :DiffusionCoefficient)

end


##############################
# Update secondary variables #
##############################

"""
    evaluate_ocp_function(func, func_type, c, T, refT, cmax)

Value at concentration `c` and temperature `T` of an open-circuit potential given as input: a
constant, a table of the stoichiometry `c / cmax`, or a function or expression of
`(c, T, refT, cmax)`. The branches and decay rates of OCP hysteresis take the same forms.
"""
function evaluate_ocp_function(func, func_type, c, T, refT, cmax)
    if func_type == :interpolator
        return func(c / cmax)
    elseif func_type == :expression || func_type == :function
        return func(c, T, refT, cmax)
    elseif func_type == :constant
        return func
    else
        error("Open Circuit Potential function type not recognized")
    end
end

@jutul_secondary(
    function update_vocp!(
            OpenCircuitPotential,
            tv::OpenCircuitPotential,
            model::SimulationModel{<:Any, ActiveMaterialP2D{label, D, T, Di}, <:Any, <:Any},
            Temperature,
            SurfaceConcentration,
            EntropyChange,
            ix,
        ) where {label, D, T, Di}

        ocp_func = model.system.params[:ocp_func]
        function_type = model.system.params[:ocp_func_type]

        cmax = model.system.params[:maximum_concentration]
        refT = model.system.params[:reference_temperature]

        for cell in ix

            @inbounds OpenCircuitPotential[cell] = evaluate_ocp_function(ocp_func, function_type, SurfaceConcentration[cell], Temperature[cell], refT, cmax)

        end

        if model.system.params[:include_entropy_change]

            for cell in ix

                @inbounds OpenCircuitPotential[cell] += EntropyChange[cell] * (Temperature[cell] - refT)

            end

        end

    end
)

@jutul_secondary(
    function update_entropychange!(
            EntropyChange,
            tv::EntropyChange,
            model::SimulationModel{<:Any, ActiveMaterialP2D{label, D, T, Di}, <:Any, <:Any},
            SurfaceConcentration,
            ix
        ) where {label, D, T, Di}


        if !model.system.params[:include_entropy_change]
            return
        end

        entropy_change_function = model.system.params[:entropy_change_func]
        function_type = model.system.params[:entropy_change_func_type]
        cmax = model.system.params[:maximum_concentration]

        for cell in ix

            if function_type == :interpolator

                @inbounds EntropyChange[cell] = entropy_change_function(SurfaceConcentration[cell] / cmax)

            elseif function_type == :expression || function_type == :function

                @inbounds EntropyChange[cell] = entropy_change_function(SurfaceConcentration[cell], cmax)

            elseif function_type == :constant

                @inbounds EntropyChange[cell] = entropy_change_function

            else

                error("number of arguments not implemented")

            end


        end
    end
)


@jutul_secondary(
    function update_diffusion_coefficient!(
            DiffusionCoefficient,
            tv::DiffusionCoefficient,
            model::SimulationModel{<:Any, ActiveMaterialP2D{label, D, T, Di}, <:Any, <:Any},
            Temperature,
            SurfaceConcentration,
            DiffusionCoefficientFactor,
            ix,
        ) where {label, D, T, Di}

        diffusion_coefficient_function = model.system.params[:diffusion_coefficient_func]
        function_type = model.system.params[:diffusion_coefficient_func_type]

        cmax = model.system.params[:maximum_concentration]
        temperature_dependence_model = Symbol(model.system.params[:setting_temperature_dependence])
        refT = model.system.params[:reference_temperature]

        Ea = haskey(model.system.params, :activation_energy_of_diffusion) ?
            model.system.params[:activation_energy_of_diffusion] :
            0.0

        if Jutul.haskey(model.system.params, :diff_funcexp)
            theta0 = model.system.params[:theta0]
            theta100 = model.system.params[:theta100]
        end


        for cell in ix

            if function_type == :expression || function_type == :function

                @inbounds DiffusionCoefficient[cell] = temperature_dependent(Temperature[cell], diffusion_coefficient_function(SurfaceConcentration[cell], Temperature[cell], refT, cmax), Ea, temperature_dependence_model, refT)

            elseif function_type == :interpolator

                @inbounds DiffusionCoefficient[cell] = temperature_dependent(Temperature[cell], diffusion_coefficient_function(SurfaceConcentration[cell] / cmax), Ea, temperature_dependence_model, refT)

            elseif function_type == :constant

                @inbounds DiffusionCoefficient[cell] = temperature_dependent(Temperature[cell], diffusion_coefficient_function, Ea, temperature_dependence_model, refT)

            else
                error("Diffusion Coefficient function type not recognized")
            end
            @inbounds DiffusionCoefficient[cell] *= DiffusionCoefficientFactor[cell]
        end
    end
)

@jutul_secondary(
    function update_reaction_rate!(
            ReactionRateConstant,
            tv::ReactionRateConstant,
            model::SimulationModel{<:Any, ActiveMaterialP2D{label, D, T, Di}, <:Any, <:Any},
            SurfaceConcentration,
            Temperature,
            ReactionRateConstantFactor,
            ix
        ) where {label, D, T, Di}

        reaction_rate_function = model.system.params[:reaction_rate_constant_func]
        function_type = model.system.params[:reaction_rate_constant_func_type]


        Ea = hasproperty(model.system.params, :activation_energy_of_reaction) ? model.system.params[:activation_energy_of_reaction] : 0.0

        cmax = model.system.params[:maximum_concentration]
        temperature_dependence_model = Symbol(model.system.params[:setting_temperature_dependence])
        refT = model.system.params[:reference_temperature]


        for cell in ix

            if function_type == :expression || function_type == :function

                @inbounds ReactionRateConstant[cell] = temperature_dependent(Temperature[cell], reaction_rate_function(SurfaceConcentration[cell], Temperature[cell], refT, cmax), Ea, temperature_dependence_model, refT)

            elseif function_type == :interpolator

                @inbounds ReactionRateConstant[cell] = temperature_dependent(Temperature[cell], reaction_rate_function(SurfaceConcentration[cell] / cmax), Ea, temperature_dependence_model, refT)

            elseif function_type == :constant

                @inbounds ReactionRateConstant[cell] = temperature_dependent(Temperature[cell], reaction_rate_function, Ea, temperature_dependence_model, refT)

            else
                error("Reaction Rate Constant function type not recognized")
            end
            @inbounds ReactionRateConstant[cell] *= ReactionRateConstantFactor[cell]
        end
    end
)

@jutul_secondary(
    function update_solid_diffusion_flux!(
            SolidDiffFlux,
            tv::SolidDiffFlux,
            model::SimulationModel{<:Any, ActiveMaterialP2D{label, D, T, Di}, <:Any, <:Any},
            ParticleConcentration,
            DiffusionCoefficient,
            ix,
        ) where {label, D, T, Di}
        s = model.system
        for cell in ix
            @inbounds @views update_solid_flux!(SolidDiffFlux[:, cell], ParticleConcentration[:, cell], DiffusionCoefficient[cell], s)
        end
    end
)


function update_solid_flux!(flux, ParticleConcentration, D, system::ActiveMaterialP2D)
    # compute lithium flux in particle, using harmonic averaging. At the moment D has a constant value within particle
    # (the diffusion coefficient of the cell, evaluated at the surface concentration) but this is going to change.

    disc = system.discretization
    N = disc[:N]
    hT = disc[:hT]

    @inline globFace(i::Int64) = i + 1

    for i in 1:(N - 1)
        # At the moment D is equal in the whole domain, but it will be changed later
        T1 = hT[globFace(i)] * D
        T2 = hT[globFace(i)] * D
        T = 1 / (1 / T1 + 1 / T2)

        flux[i] = -T * (ParticleConcentration[i + 1] - ParticleConcentration[i])

    end

    return
end

########################################
# update equations for solid diffusion #
########################################

function Jutul.update_equation_in_entity!(
        eq_buf,
        self_cell,
        state,
        state0,
        eq::SolidMassCons,
        model,
        dt,
        ldisc = Nothing,
    )

    disc = model.system.discretization
    N = length(eq_buf)
    hT = disc[:hT]
    vols = disc[:vols]
    div = disc[:div]

    ParticleConcentration = @views state.ParticleConcentration[:, self_cell]
    Cp0 = @views state0.ParticleConcentration[:, self_cell]
    flux = @views state.SolidDiffFlux[:, self_cell]
    SurfaceConcentration = state.SurfaceConcentration[self_cell]
    D = state.DiffusionCoefficient[self_cell]

    for i in 1:N
        eq_buf[i] = vols[i] * (ParticleConcentration[i] - Cp0[i]) / dt
    end

    for k in 1:length(div)
        i, j, sgn = div[k]
        eq_buf[i] += sgn * flux[j]
    end

    return eq_buf[N] += hT[N + 1] * D * (ParticleConcentration[N] - SurfaceConcentration)

end


function Jutul.update_equation_in_entity!(
        eq_buf,
        self_cell,
        state,
        state0,
        eq::SolidDiffusionBc,
        model,
        dt,
        ldisc = Nothing,
    )

    disc = model.system.discretization
    N = disc[:N]
    hT = disc[:hT]

    ParticleConcentration = state.ParticleConcentration[N, self_cell]
    SurfaceConcentration = state.SurfaceConcentration[self_cell]
    D = state.DiffusionCoefficient[self_cell]

    return eq_buf[] = hT[N + 1] * D * (ParticleConcentration - SurfaceConcentration)

end


#####################################################
# We setup the case with full no particle diffusion #
#####################################################


function Jutul.select_primary_variables!(
        S,
        system::ActiveMaterialNoParticleDiffusion,
        model::SimulationModel,
    )
    S[:ElectricPotential] = ElectricPotential()
    return S[:Concentration] = Concentration()

end

function Jutul.select_secondary_variables!(
        S,
        system::ActiveMaterialNoParticleDiffusion,
        model::SimulationModel,
    )

    S[:Charge] = Charge()
    S[:Mass] = Mass()
    S[:OpenCircuitPotential] = OpenCircuitPotential()
    return S[:ReactionRateConstant] = ReactionRateConstant()

end

function Jutul.select_parameters!(
        S,
        system::ActiveMaterialNoParticleDiffusion,
        model::SimulationModel,
    )

    S[:Temperature] = Temperature()
    S[:ElectronicConductivity] = ElectronicConductivity()
    S[:Diffusivity] = Diffusivity()
    S[:VolumeFraction] = VolumeFraction()

    return if Jutul.hasentity(model.data_domain, BoundaryDirichletFaces())
        S[:BoundaryVoltage] = BoundaryPotential(:ElectricPotential)
    end

end

function Jutul.select_equations!(
        eqs,
        system::ActiveMaterialNoParticleDiffusion,
        model::SimulationModel,
    )

    disc = model.domain.discretizations.flow
    eqs[:charge_conservation] = ConservationLaw(disc, :Charge)
    return eqs[:mass_conservation] = ConservationLaw(disc, :Mass)

end


function Jutul.select_minimum_output_variables!(
        out,
        system::ActiveMaterialNoParticleDiffusion,
        model::SimulationModel,
    )
    push!(out, :Charge)
    push!(out, :Mass)
    push!(out, :OpenCircuitPotential)
    return push!(out, :Temperature)

end


# @jutul_secondary(
#     function update_vocp!(OpenCircuitPotential ,
#                           tv::OpenCircuitPotential ,
#                           model::SimulationModel{<:Any, ActiveMaterialNoParticleDiffusion{T}, <:Any, <:Any},
#                           Concentration       ,
#                           ix
#                           ) where T

#         ocp_func = model.system.params[:ocp_func]
#         cmax     = model.system.params[:maximum_concentration]
#         refT     = 298.15
#         ocp_eq   = model.system.params[:ocp_eq]
#         global ocp_ex = ocp_eq
#         for cell in ix
#             ################### Lorena #############
#             global c = SurfaceConcentration[cell]
#             @inbounds OpenCircuitPotential[cell] = ocp_func(ocp_eq,SurfaceConcentration[cell], refT, cmax)
#             #@inbounds OpenCircuitPotential[cell] = @evaluate_ocp_function(ocp_eq , SurfaceConcentration[cell], refT, cmax)
#             ########################################
#             #@inbounds OpenCircuitPotential[cell] = ocp_func(Concentration[cell], refT, cmax)
#         end
#     end
# )

@jutul_secondary(
    function update_vocp!(
            OpenCircuitPotential,
            tv::OpenCircuitPotential,
            model::SimulationModel{<:Any, ActiveMaterialNoParticleDiffusion{T}, <:Any, <:Any},
            Temperature,
            SurfaceConcentration,
            ix,
        ) where {T}

        ocp_func = model.system.params[:ocp_func]

        cmax = model.system.params[:maximum_concentration]
        refT = model.system.params[:reference_temperature]

        if Jutul.haskey(model.system.params, :ocp_funcexp)
            theta0 = model.system.params[:theta0]
            theta100 = model.system.params[:theta100]
        end


        for cell in ix

            if Jutul.haskey(model.system.params, :ocp_funcexp)

                @inbounds OpenCircuitPotential[cell] = ocp_func(SurfaceConcentration[cell], Temperature[cell], refT, cmax)

            elseif Jutul.haskey(model.system.params, :ocp_funcdata)

                @inbounds OpenCircuitPotential[cell] = ocp_func(SurfaceConcentration[cell] / cmax)

            else

                @inbounds OpenCircuitPotential[cell] = ocp_func(SurfaceConcentration[cell], Temperature[cell], cmax)

            end
        end
    end
)

@jutul_secondary(
    function update_reaction_rate!(
            ReactionRateConstant,
            tv::ReactionRateConstant,
            model::SimulationModel{<:Any, ActiveMaterialNoParticleDiffusion{T}, <:Any, <:Any},
            SurfaceConcentration,
            ix,
        ) where {T}
        rate_func = model.system.params[:reaction_rate_constant_func]
        for i in ix
            @inbounds ReactionRateConstant[i] = rate_func(SurfaceConcentration[i], Temperature[i])
        end
    end
)
