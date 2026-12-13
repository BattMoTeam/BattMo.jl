export ModelConfigured


"""
	abstract type ModelConfigured

Abstract type representing a model.
All models should inherit from this type.
"""
abstract type ModelConfigured end

abstract type Battery <: ModelConfigured end


function setup_model!(model::M, input, grids, couplings; global_maps = nothing, kwargs...) where {M <: Battery}

    # setup the submodels and also return a coupling structure which is used to setup later the cross-terms
    submodels = setup_submodels(model, input, grids, couplings; global_maps = global_maps, kwargs...)

    # Combine sub models into MultiModel
    model = setup_multimodel(model, submodels, input)

    # Compute the volume fractions
    setup_volume_fractions!(model, grids, couplings["Electrolyte"])

    # setup the parameters (for each model, some parameters are declared, which gives the possibility to compute
    # sensitivities)
    parameters = set_parameters(model, input)

    # setup the cross terms which couples the submodels.
    setup_coupling_cross_terms!(model, parameters, couplings)

    setup_initial_control_policy!(model.multimodel[:Control].system.policy, input, parameters)
    #model.context = DefaultContext()

    output = (
        model = model,
        parameters = parameters,
    )

    return output

end

#################################################################
# Setup grids and coupling for the given geometrical parameters #
#################################################################

function setup_grids_and_couplings(model::M, input) where {M <: Battery}


    case_type = input.model_settings["ModelFramework"]

    if case_type == "P2D"

        grids, couplings, global_maps = one_dimensional_grid(model, input)

    elseif case_type == "P4D Pouch"

        grids, couplings, global_maps = pouch_grid(model, input)

    elseif case_type == "P4D Cylindrical"

        grids, couplings, global_maps = jelly_roll_grid(model, input)

    else
        error("geometry case type not recognized")

    end

    return grids, couplings, global_maps

end

function setup_component(
        grid::FiniteVolumeMesh,
        sys;
        flow_discretization::String = "GeneralAD",
        dirichletBoundary = nothing,
        kwargs...,
    )

    domain = DataDomain(grid)

    # operators only use geometry not property
    k = ones(number_of_cells(grid))

    T = compute_face_trans(domain, k)
    T_hf = compute_half_face_trans(domain, k)
    T_b = compute_boundary_trans(domain, k)

    domain[:trans, Faces()] = T
    domain[:halfTrans, HalfFaces()] = T_hf
    domain[:halftransfaces, Faces()] = setup_half_trans_faces(domain)
    domain[:bcTrans, BoundaryFaces()] = T_b

    if flow_discretization == "GeneralAD"
        flow = PotentialFlow(grid)
    else
        flow = TwoPointPotentialFlowHardCoded(grid)
    end
    disc = (flow = flow,)

    if !isnothing(dirichletBoundary)

        bfaces = dirichletBoundary["boundaryfaces"]
        nb = size(bfaces, 1)
        domain.entities[BoundaryDirichletFaces()] = nb

        bcDirFace = dirichletBoundary["boundaryfaces"] # in BoundaryFaces indexing
        bcDirCell = dirichletBoundary["cells"]

        bcDirInd = Vector{Int64}(1:nb)
        domain[:bcDirHalfTrans, BoundaryDirichletFaces()] = domain[:bcTrans][bcDirFace]
        domain[:bcDirCells, BoundaryDirichletFaces()] = bcDirCell
        domain[:bcDirInds, BoundaryDirichletFaces()] = bcDirInd

        if nb > 0
            disc = (flow = flow, dirichlet = dirichlet_boundary_data(domain[:bcDirHalfTrans], bcDirCell))
        end

    end

    domain = DiscretizedDomain(domain, disc)

    model = SimulationModel(domain, sys; kwargs...)

    return model

end

"""
    dirichlet_boundary_data(half_transmissibilities, cells)

Dirichlet boundary faces of a component, given by the half transmissibility and the cell of each face,
grouped by cell: the faces of `cells[i]` are the entries `offsets[i]:(offsets[i + 1] - 1)` of
`half_trans` and `faces` (the face numbers), in their original order. A parallel loop over the cells
then writes each cell once. The data is stored in the discretization, which Jutul moves to a device
backend with the model.
"""
function dirichlet_boundary_data(half_transmissibilities, cells)
    # Stable: the faces of a cell keep their order, and so does the sum of their fluxes.
    order = sortperm(cells)
    sorted_cells = cells[order]
    unique_cells = unique(sorted_cells)
    offsets = [searchsortedfirst(sorted_cells, cell) for cell in unique_cells]
    push!(offsets, length(sorted_cells) + 1)
    return (
        cells = Vector{Int}(unique_cells),
        offsets = offsets,
        half_trans = half_transmissibilities[order],
        faces = order,
    )
end

######################
# Transmissibilities #
######################

function getTrans(
        model1::Dict{String, <:Any},
        model2::Dict{String, Any},
        faces,
        cells,
        quantity::String,
    )
    """ setup transmissibility for coupling between models at boundaries"""

    hT1 = getHalfTrans(model1, faces[:, 1], cells[:, 1], quantity)
    hT2 = getHalfTrans(model2, faces[:, 2], cells[:, 2], quantity)

    T = 1.0 ./ (1.0 ./ hT1 + 1.0 ./ hT2)

    return T

end

function getTrans(
        model1::SimulationModel,
        model2::SimulationModel,
        bcfaces,
        bccells,
        parameters1,
        parameters2,
        quantity,
    )
    """ setup transmissibility for coupling between models at boundaries."""

    d1 = physical_representation(model1)
    d2 = physical_representation(model2)

    bcTrans1 = d1[:bcTrans][bcfaces[:, 1]]
    bcTrans2 = d2[:bcTrans][bcfaces[:, 2]]
    cells1 = bccells[:, 1]
    cells2 = bccells[:, 2]

    s1 = parameters1[quantity][cells1]
    s2 = parameters2[quantity][cells2]

    T = 1.0 ./ ((1.0 ./ (bcTrans1 .* s1)) + (1.0 ./ (bcTrans2 .* s2)))

    return T

end

function getHalfTrans(
        model::SimulationModel,
        bcfaces,
        bccells,
        parameters,
        quantity,
    )
    """ recover half transmissibilities for boundary faces and  weight them by the coefficient sent as quantity for the corresponding given cells. Note the indexing in BoundaryFaces is used"""

    d = physical_representation(model)
    bcTrans = d[:bcTrans][bcfaces]
    s = parameters[quantity][bccells]

    T = bcTrans .* s

    return T
end

function include_current_collectors(model)

    if haskey(model.models, :NegativeElectrodeCurrentCollector)
        include_cc = true
        @assert haskey(model.models, :PositiveElectrodeCurrentCollector)
    else
        include_cc = false
        @assert !haskey(model.models, :PositiveElectrodeCurrentCollector)
    end

    return include_cc

end
