export
    half_face_two_point_kgrad

@jutul_secondary function update_ion_mass!(
        acc,
        tv::Mass,
        model,
        ElectrolyteConcentration,
        Volume,
        VolumeFraction,
        ix,
    )
    for i in ix
        @inbounds acc[i] = ElectrolyteConcentration[i] * Volume[i] * VolumeFraction[i]
    end
end

@jutul_secondary function update_as_secondary!(
        acc,
        tv::Charge,
        model,
        ElectricPotential,
        ix,
    )
    for i in ix
        @inbounds acc[i] = 0.0
    end
end

#####################
# Gradient operator #
#####################


""" 
   harmonic_average(c1, c2, k)

Computes the harmonic average weighted with half-transmissibilities

# Arguments

- `c1` : first cell input, tuple with keys :cell (cell index) and :htrans (value of half-transmissibility)
- `c2` : second cell input, same format as `c1`
- `k`  : vector containing the value to be average

"""
@inline function harmonic_average(c1, c2, ht1, ht2, k)


    @inbounds l = k[c1]
    @inbounds r = k[c2]
    @inbounds htl = ht1
    @inbounds htr = ht2

    return 1.0 / (1.0 / (htl * l) + 1.0 / (htr * r))

end

@inline grad(c_self, c_other, p::AbstractArray) = @inbounds (p[c_other] - p[c_self])


@inline function half_face_two_point_kgrad(
        c_self,
        c_other,
        ht_self,
        ht_other,
        phi::AbstractArray,
        k::AbstractArray,
    )

    k_av = harmonic_average(c_self, c_other, ht_self, ht_other, k)
    grad_phi = grad(c_self, c_other, phi)

    return k_av * grad_phi

end

function get_half_trans(state, face, cell, other_cell, face_sign)
    htrans = state.HalfFaceTransmissibility
    l = htrans[1, face]
    r = htrans[2, face]
    if face_sign > 0
        out = (l, r)
    else
        out = (r, l)
    end

    return out

end


@inline function Jutul.face_flux!(q_i, face, eq::ConservationLaw, state, model::BattMoModel, dt, flow_disc::PotentialFlow, ldisc)

    # Inner version, for generic flux
    kgrad, upw = ldisc.face_disc(face)
    (; left, right, face_sign) = kgrad

    return Jutul.face_flux!(q_i, left, right, face, face_sign, eq, state, model, dt, flow_disc)

end

function compute_flux(::Val{:Mass}, model, state, cell, other_cell, face, face_sign)

    htrans_cell, htrans_other = get_half_trans(state, face, cell, other_cell, face_sign)
    q = -half_face_two_point_kgrad(cell, other_cell, htrans_cell, htrans_other, state.ElectrolyteConcentration, state.Diffusivity)

    return q
end

function Jutul.face_flux!(::T, c, other, face, face_sign, eq::ConservationLaw{:Mass, <:Any}, state, model, dt, flow_disc) where {T}

    q = compute_flux(Val(:Mass), model, state, c, other, face, face_sign)

    return T(q)
end

function compute_flux(::Val{:Charge}, model, state, cell, other_cell, face, face_sign)

    htrans_cell, htrans_other = get_half_trans(state, face, cell, other_cell, face_sign)
    q = -half_face_two_point_kgrad(cell, other_cell, htrans_cell, htrans_other, state.ElectricPotential, state.ElectronicConductivity)

    return q

end

function Jutul.face_flux!(::T, c, other, face, face_sign, eq::ConservationLaw{:Charge, <:Any}, state, model, dt, flow_disc) where {T}

    q = compute_flux(Val(:Charge), model, state, c, other, face, face_sign)
    return T(q)

end

function Jutul.face_flux!(::T, cell, other_cell, face, face_sign, eq::ConservationLaw{:Energy, <:Any}, state, model, dt, flow_disc) where {T}

    htrans_cell, htrans_other = get_half_trans(state, face, cell, other_cell, face_sign)
    q = -half_face_two_point_kgrad(cell, other_cell, htrans_cell, htrans_other, state.Temperature, state.ElectronicConductivity)

    return T(q)

end


export output_flux

function output_flux(model, state, parameters, eqname = :mass_conservation)

    n = number_of_faces(model)
    N = model.domain.representation.neighborship
    out = zeros(n)
    fd = model.domain.discretizations.flow
    dt = NaN

    state_t = convert_to_immutable_storage(merge(state, parameters))

    if haskey(model.equations, eqname)
        eq = model.equations[eqname]
        for i in eachindex(out)
            l = N[1, i]
            r = N[2, i]
            out[i] = Jutul.face_flux!(1.0, l, r, i, 1, eq, state_t, model, dt, fd)
        end
    else
        @. out = NaN
    end
    return out
end

####################
# Setup Parameters #
####################

function Jutul.select_parameters!(prm, D::MinimalTpfaGrid, model::BattMoModel)
    prm[:HalfFaceTransmissibility] = HalfFaceTransmissibility()
    prm[:Volume] = Volume()
    prm[:VolumeFraction] = VolumeFraction()
    return prm
end

function Jutul.select_parameters!(prm, d::DataDomain, model::BattMoModel)
    prm[:HalfFaceTransmissibility] = HalfFaceTransmissibility()
    prm[:Volume] = Volume()
    return prm
end


#######################
# Boundary conditions #
#######################


function Jutul.apply_boundary_conditions!(storage, parameters, model::BattMoModel)
    # Typed equation definitions: the loop is unrolled, instead of dispatching at run time
    # and copying the model to the heap for every equation at every linearization
    Jutul.foreach_definition(storage.equation_definitions, storage.equations) do key, eq, eq_s
        apply_bc_to_equation!(storage, parameters, model, eq, eq_s)
    end
    return
end


function apply_bc_to_equation!(storage, parameters, model::BattMoModel, eq::ConservationLaw{:Charge}, eq_s)
    discretizations = model.domain.discretizations
    if haskey(discretizations, :dirichlet)
        acc = get_diagonal_entries(eq, eq_s)
        add_boundary_potential_flux!(acc, storage.state, discretizations.dirichlet, model.context)
    end
    return
end

apply_bc_to_equation!(storage, parameters, model::BattMoModel, eq, eq_s) = nothing

"""
    add_cell_boundary_flux!(acc, potential, boundary_voltage, conductivity, dirichlet, i)

Add the flux through the Dirichlet faces of the `i`-th boundary cell of `dirichlet` to its charge balance. Each call
writes one cell, so the cells can be processed in parallel, also as a device kernel.
"""
@inline function add_cell_boundary_flux!(acc, potential, boundary_voltage, conductivity, dirichlet, i)
    (; cells, offsets, half_trans, faces) = dirichlet
    @inbounds cell = cells[i]
    @inbounds for k in offsets[i]:(offsets[i + 1] - 1)
        acc[cell] += conductivity[cell] * half_trans[k] * (potential[cell] - value(boundary_voltage[faces[k]]))
    end
    return acc
end

# Function barrier: the state cannot be inferred from the storage, so the loop is compiled here for its concrete
# type. On the CPU a plain loop: the boundary has few cells, and the closure of a threaded loop would allocate.
function add_boundary_potential_flux!(acc, state, dirichlet, context)
    potential = state.ElectricPotential
    boundary_voltage = state.BoundaryVoltage
    conductivity = state.ElectronicConductivity
    for i in eachindex(dirichlet.cells)
        add_cell_boundary_flux!(acc, potential, boundary_voltage, conductivity, dirichlet, i)
    end
    return acc
end

# On a device backend, a kernel over the boundary cells.
function add_boundary_potential_flux!(acc, state, dirichlet, context::Jutul.KernelAbstractionsContext)
    potential = state.ElectricPotential
    boundary_voltage = state.BoundaryVoltage
    conductivity = state.ElectronicConductivity
    Jutul.threaded_loop(length(dirichlet.cells), context) do i
        add_cell_boundary_flux!(acc, potential, boundary_voltage, conductivity, dirichlet, i)
    end
    return acc
end

function setup_half_trans_faces(domain)

    g = domain.representation
    neighbors = get_neighborship(g)

    d = domain

    cells = d[:half_face_cells]
    faces = d[:half_face_faces]

    pos = []
    for (cell, face) in zip(cells, faces)
        if neighbors[1, face] == cell
            push!(pos, 1)
        else
            push!(pos, 2)
        end
    end

    A = hcat(faces, pos, cells)

    ind = sortperm(eachrow(A))

    hT = d[:halfTrans]
    hT = hT[ind]
    hT = reshape(hT, (2, :))

    return hT

end
