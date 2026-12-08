# Adapt rules for BattMo models on a device backend (Jutul's `transfer_to_backend`). A kernel argument must
# be isbits once its arrays are converted: the rules convert the arrays inside BattMo's systems, solid
# diffusion discretization and cross terms, and replace the mesh, which kernels do not use.

"""
    DeviceMesh(cells, faces)

Stand-in for the mesh of a BattMo model on a device backend. The kernels need only the entity counts; the
mesh itself holds host arrays and dictionaries, which are not valid kernel arguments.
"""
struct DeviceMesh <: JutulMesh
    cells::Int
    faces::Int
end

Jutul.number_of_cells(mesh::DeviceMesh) = mesh.cells
Jutul.number_of_faces(mesh::DeviceMesh) = mesh.faces

# The domain type is bounded: written with `<:Any`, as in the alias BattMoModel, Julia ranks Jutul's generic
# rule for models first and this one is not used.
function Adapt.adapt_structure(context::Jutul.KernelAbstractionsContext, model::SimulationModel{D, S}) where {D <: JutulDomain, S <: BattMoSystem}
    domain = model.domain
    mesh = DeviceMesh(count_entities(domain, Cells()), count_entities(domain, Faces()))
    compact_domain = DiscretizedDomain(mesh, domain.discretizations, domain.entities, domain.global_map)
    compact_model = SimulationModel(
        compact_domain, model.system, model.context, model.formulation, model.data_domain,
        model.primary_variables, model.secondary_variables, model.parameters, model.equations,
        model.output_variables, model.extra, model.optimization_level,
    )
    return invoke(Adapt.adapt_structure, Tuple{Jutul.KernelAbstractionsContext, SimulationModel}, context, compact_model)
end

"""
    device_parameters(to, params)

The parameters of a system as a `NamedTuple`, adapted to `to`. Adapt converts the values of a `NamedTuple`
recursively, also inside BattMo's parameter functions, which the rule of Jutul's parameter storage does not
do for the conversion to kernel arguments.
"""
device_parameters(to, params) = Adapt.adapt(to, NamedTuple{keys(params)}(values(params)))

function Adapt.adapt_structure(to, system::ActiveMaterial{label}) where {label}
    params = device_parameters(to, system.params)
    discretization = Adapt.adapt(to, system.discretization)
    return ActiveMaterial{label, typeof(discretization), typeof(params)}(params, discretization)
end

function Adapt.adapt_structure(to, system::Electrolyte)
    params = device_parameters(to, system.params)
    return Electrolyte{typeof(params)}(params)
end

function Adapt.adapt_structure(to, system::CurrentCollector)
    params = device_parameters(to, system.params)
    return CurrentCollector{typeof(params)}(params)
end

"""
    DeviceP2Ddiscretization(data)

Immutable copy of a `P2Ddiscretization` for a device backend, where the discretization is part of a kernel
argument and must be stored inline.
"""
struct DeviceP2Ddiscretization{T} <: SolidDiffusionDiscretization
    data::T
end

Base.getindex(disc::DeviceP2Ddiscretization, key::Symbol) = disc.data[key]

Adapt.adapt_structure(to, disc::P2Ddiscretization) = DeviceP2Ddiscretization(disc.data)

Adapt.@adapt_structure TPFAInterfaceFluxCT
Adapt.@adapt_structure AccumulatorInterfaceFluxCT
Adapt.@adapt_structure ButlerVolmerActmatToElyteCT
Adapt.@adapt_structure ButlerVolmerElyteToActmatCT
Adapt.@adapt_structure ButlerVolmerInterfaceFluxCT
