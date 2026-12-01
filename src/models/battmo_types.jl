export BattMoSystem, CurrentCollector
export vonNeumannBC, DirichletBC, BoundaryCondition, MinimalTpfaGrid
export ChargeFlow, BoundaryPotential, BoundaryCurrent
export ElectricPotential, ElectrolyteConcentration, Temperature, Charge, Mass
export BCCurrent
export TPFAInterfaceFluxCT, ButlerVolmerActmatToElyteCT, ButlerVolmerElyteToActmatCT, ButlerVolmerInterfaceFluxCT
export BoundaryDirichletFaces

struct BoundaryDirichletFaces <: Jutul.JutulEntity end

abstract type BattMoSystem <: JutulSystem end
# Alias for a general electro-chemical model

function Base.getindex(system::BattMoSystem, key::Symbol)
    return system.params[key]
end

const BattMoModel = SimulationModel{<:Any, <:BattMoSystem, <:Any, <:Any}

const BatteryModel = MultiModel{<:Battery}

abstract type BattMoGrid <: JutulMesh end

# Potential variables

abstract type Potential <: ScalarVariable end
struct ElectricPotential <: Potential end

# minimum_value(::ElectricPotential) = -10
# maximum_value(::ElectricPotential) = 10
# absolute_increment_limit(::ElectricPotential) = 0.

struct ElectrolyteConcentration <: Potential end
Jutul.minimum_value(::ElectrolyteConcentration) = 0.0
# maximum_value(:ElectrolyteConcentration)   = 10000
# absolute_increment_limit(:ElectrolyteConcentration) = 500
# relative_increment_limit(:ElectrolyteConcentration) = 0.1

struct Temperature <: Potential end
struct BruggemanCoefficient <: ScalarVariable end

Jutul.default_value(model, ::BruggemanCoefficient) = 1.5

struct ElectronicConductivity <: ScalarVariable end
struct Diffusivity <: ScalarVariable end

# Jutul.variable_scale(::Diffusivity) = 1e-10

# Accumulation variables

struct Charge <: ScalarVariable end
struct Mass <: ScalarVariable end
struct Energy <: ScalarVariable end

# Boundary variables

const BCCurrent = Dict(
    :Charge => :BCCharge,
    :Mass => :BCMass,
    :Energy => :BCCurrent,
)

struct BoundaryPotential{label} <: ScalarVariable
    function BoundaryPotential(label::Symbol)
        return new{label}()
    end
end

Jutul.associated_entity(::BoundaryPotential) = BoundaryDirichletFaces()

struct BoundaryCurrent{label, C} <: ScalarVariable
    cells::C
    function BoundaryCurrent(cells::C, label::Symbol) where {C}
        return new{label, C}(cells)
    end
end

Jutul.associated_entity(::BoundaryCurrent) = BoundaryDirichletFaces()

struct MinimalTpfaGrid{V, N, NT, B, BT, M} <: BattMoGrid
    """
    Simple grid for a electro chemical component
    """
    volumes::V

    neighborship::N    # Internal faces only
    halftransfaces::NT # half transmissibilities for the internal faces

    cell_face_tbl::N  # cell-face pairs
    cell_face_hT::BT  # value of the half-transmissibility for the corresponding cell-face pair

    P::M              # Tensor to map from cells to faces, not used for the moment
    S::M              # Tensor map cell vector to cell scalar, not used for the moment

    vol_frac::V

    function MinimalTpfaGrid(
            volumes,
            N,
            N_hT,
            cf,  # cell-face pairs
            cf_hT,  # value of the half-transmissibility for the corresponding cell-face pair
            vf,
        )

        nc = length(volumes)

        volumes::AbstractVector
        @assert all(volumes .> 0)

        @assert size(N, 1) == 2
        if length(N) > 0
            @assert minimum(N) > 0
            @assert maximum(N) <= nc
        end

        nf = size(N, 2)
        @assert size(N_hT, 1) == 2
        @assert size(N_hT, 2) == nf

        if isempty(vf)
            vf = 1
        end
        if length(vf) != nc
            vf = vf * ones(nc)
        end

        P = []
        S = []

        return new{
            typeof(volumes),
            typeof(N),
            typeof(N_hT),
            typeof(cf),
            typeof(cf_hT),
            typeof(P),
        }(
            volumes,
            N,
            N_hT,
            cf,
            cf_hT,
            P,
            S,
            vf,
        )

    end

end

function Jutul.declare_entities(G::MinimalTpfaGrid)
    # cells
    c = (entity = Cells(), count = length(G.volumes))
    # faces
    f = (entity = Faces(), count = size(G.neighborship, 2))
    return [c, f]
end

function Base.getindex(grid::MinimalTpfaGrid, key::Symbol)
    return getfield(grid, key)
end


function Jutul.number_of_cells(G::MinimalTpfaGrid)
    return length(G.volumes)
end

Base.show(io::IO, g::MinimalTpfaGrid) = print(io, "MinimalTpfaGrid ($(number_of_cells(g)) cells, $(number_of_faces(g)) faces)")
################
# Constructors #
################

struct TPFAInterfaceFluxCT{T, F} <: AdditiveCrossTerm
    target_cells::T
    source_cells::T
    trans::F
    function TPFAInterfaceFluxCT(target::T, source::T, trans::F) where {T, F}
        return new{T, F}(target, source, trans)
    end
end

export AccumulatorInterfaceFluxCT
struct AccumulatorInterfaceFluxCT{T, F} <: AdditiveCrossTerm
    target_cell::Int
    source_cells::T
    trans::F
    function AccumulatorInterfaceFluxCT(target::Integer, source::T, trans::F) where {T, F}
        return new{T, F}(Int(target), source, trans)
    end
end

struct ButlerVolmerActmatToElyteCT{T} <: AdditiveCrossTerm
    target_cells::T
    source_cells::T
end

struct ButlerVolmerElyteToActmatCT{T} <: AdditiveCrossTerm
    target_cells::T
    source_cells::T
end

## used in no particle diffusion model
struct ButlerVolmerInterfaceFluxCT{T} <: AdditiveCrossTerm
    target_cells::T
    source_cells::T
end

function data_domain_helper(d::DataDomain, k::Symbol)
    r = physical_representation(d)
    if r isa DataDomain
        d = r
    end
    return d[k]
end

## Volume
struct Volume <: ScalarVariable end
Jutul.associated_entity(::Volume) = Cells()

function Jutul.default_parameter_values(d::DataDomain, model::SimulationModel{O, S, F, C}, ::Volume, symb) where {G <: MinimalTpfaGrid, D, E, M, O <: DiscretizedDomain{G, D, E, M}, S, F, C}

    repG = physical_representation(model)
    return repG.volumes

end

function Jutul.default_parameter_values(d::DataDomain, model, ::Volume, symb)
    return data_domain_helper(d, :volumes)
end

Jutul.minimum_value(::Volume) = eps()

## Volume fraction
struct VolumeFraction <: ScalarVariable end
Jutul.associated_entity(::VolumeFraction) = Cells()

function Jutul.default_parameter_values(d::DataDomain, model::SimulationModel{O, S, F, C}, ::VolumeFraction, symb) where {G <: MinimalTpfaGrid, D, E, M, O <: DiscretizedDomain{G, D, E, M}, S, F, C}

    repG = physical_representation(model)
    return repG.vol_frac

end

function Jutul.default_parameter_values(d::DataDomain, model, ::VolumeFraction, symb)
    return data_domain_helper(d, :volumeFraction)
end

Jutul.minimum_value(::VolumeFraction) = eps(Float64)

struct HalfFaceTransmissibility <: Jutul.JutulVariables end
Jutul.associated_entity(::HalfFaceTransmissibility) = Faces()
Jutul.values_per_entity(model, ::HalfFaceTransmissibility) = 2

function Jutul.default_parameter_values(d::DataDomain, model, ::HalfFaceTransmissibility, symb)
    ht = d[:halftransfaces, Faces()]
    @assert size(ht, 1) == 2
    @assert size(ht, 2) == number_of_faces(d)
    return ht
end

mutable struct VariablePrecond # mutable needed?
    precond::Any
    var::Any
    eq::Any
    models::Any
    data::Any

end

function VariablePrecond(precond, var, eq, models)
    return VariablePrecond(precond, var, eq, models, nothing)
end

mutable struct BatteryGeneralPreconditioner <: JutulPreconditioner
    varpreconds::Any
    g_varprecond::Any
    params::Any
    data::Any
end

function BatteryGeneralPreconditioner(varpreconds, g_precond, params)
    return BatteryGeneralPreconditioner(varpreconds, g_precond, params, nothing)
end

function BatteryGeneralPreconditioner()
    varpreconds = Vector{VariablePrecond}()
    push!(varpreconds, VariablePrecond(Jutul.AMGPreconditioner(:ruge_stuben), :ElectricPotential, :charge_conservation, nothing))
    g_varprecond = VariablePrecond(Jutul.ILUZeroPreconditioner(), :Global, :Global, nothing)
    params = Dict()
    params["method"] = "block"
    params["post_solve_control"] = true
    params["pre_solve_control"] = true
    return BatteryGeneralPreconditioner(varpreconds, g_varprecond, params, nothing)
end
