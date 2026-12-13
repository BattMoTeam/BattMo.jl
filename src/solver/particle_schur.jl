# Linear solver for P2D and P4D models that eliminates the cell-local unknowns of every electrode cell exactly, solves
# the remaining system iteratively, and recovers the eliminated unknowns. The default for P4D models.

export ParticleSchurSolver

"""
    ParticleSchurSolver(; tolerance = 1.0e-6, max_iterations = 50, rebuild_iterations = 20, amg = (; method = :hmis, aggressive_levels = 1), eliminate_hysteresis = true, scalings = nothing)

Linear solver for P2D and P4D models, the default for P4D models with full particle diffusion (linear solver method
"ParticleSchur"). It can also be given as `linear_solver` to `solve`.

The particle unknowns of an electrode cell, its particle concentrations and surface concentration, couple only to that
cell, so their block of the Jacobian is block diagonal. Eliminate these blocks exactly with small dense factorizations
(a Schur complement), solve the reduced system for the potentials, the electrolyte concentration, and the control with
FGMRES, and recover the particle unknowns. The linearized particle equations then hold to round-off, as with a direct
solver, however fast the reaction: an iterative solve of the whole system weighs the particle equations, whose residuals
are 1e13 or more times smaller than those of charge conservation, too little to resolve them.

With OCP hysteresis, the hysteresis state of an electrode cell is local to it as well, driven by its particle
concentrations, and is eliminated with them; with `eliminate_hysteresis = false` it stays in the reduced system. The SEI
thickness and voltage drop of a cell are local to it too, and are always eliminated.

FGMRES runs on the reduced residual weighted by the inverse Newton tolerance of each equation (BattMo's equation scaling
times 1e-5, and 1e-3 for the control), so that `tolerance` applies alike to equations of very different size. The
scalings are those of `get_scalings`, computed from the model at the first solve unless given as `scalings`. Its right
preconditioner, built on the unweighted reduced matrix, applies AMG (`amg`, options of `Jutul.AMGPreconditioner`) to the
charge conservation of all potentials and then ILU(0) to the whole reduced system, as `BatteryGeneralPreconditioner`
does in its block mode. The AMG hierarchy is built once and rebuilt only after a solve that took more than
`rebuild_iterations` iterations; otherwise only its operators are updated. A tolerance of 1e-4 with a rebuild after 20
iterations kept the Newton iterations of a direct solver on P4D pouch and jelly-roll cells, with and without SEI. The
default tolerance is 1e-6: on a P4D strip with SEI and a lithium loss that depends steeply on the surface
stoichiometry, 1e-4 stopped where 1e-6 matched the direct solver (to 1e-7 mV in the median) and ran faster.
On the CPU, the particle blocks and the products with the reduced matrix run in parallel on the Julia threads, and the
ILU(0) is serial. For a Jacobian on a device backend, every step runs on the device, with the vendor ILU(0) on a GPU.
"""
mutable struct ParticleSchurSolver
    tolerance::Float64
    max_iterations::Int
    rebuild_iterations::Int
    amg::NamedTuple
    eliminate_hysteresis::Bool
    scalings::Any
    data::Any
end

function ParticleSchurSolver(; tolerance = 1.0e-6, max_iterations = 50, rebuild_iterations = 20, amg = (; method = :hmis, aggressive_levels = 1), eliminate_hysteresis = true, scalings = nothing)
    return ParticleSchurSolver(tolerance, max_iterations, rebuild_iterations, amg, eliminate_hysteresis, scalings, nothing)
end

"""The reduced matrix weighted row by row, as an operator for Krylov.jl."""
struct WeightedReducedOperator{M, W}
    matrix::M
    weights::W
end

Base.size(operator::WeightedReducedOperator) = size(operator.matrix)
Base.size(operator::WeightedReducedOperator, dimension) = size(operator.matrix, dimension)
Base.eltype(::WeightedReducedOperator) = Float64

function LinearAlgebra.mul!(y, operator::WeightedReducedOperator, x)
    LinearAlgebra.mul!(y, operator.matrix, x)
    y .*= operator.weights
    return y
end

"""The preconditioner of the weighted reduced system, as an operator for Krylov.jl."""
struct ReducedPreconditioner{D}
    data::D
end

LinearAlgebra.mul!(z, preconditioner::ReducedPreconditioner, v) = apply_reduced_preconditioner!(z, preconditioner.data, v)

"""
    ParticleBlocks

The particle blocks of a Jacobian and their couplings, in flat arrays: the data of block `b` are the entries
`offsets[b]:(offsets[b + 1] - 1)` of each array, for its own offsets. Per block: its unknowns (`block_indices`, also
the positions of its particle solution), the entries of the Jacobian within the block (`particle_entries`: row and
column in the block, position among the stored values), from its rows to reduced columns (`to_reduced`: row in the
block, slot of the column, position), and from reduced rows to its columns (`from_reduced`: slot of the row, column in
the block, position); the reduced columns (`columns`) and rows (`coupled_rows`) of the slots; the entries of the
reduced matrix that its couplings update (`product_targets`, rows by columns), and its corrections (unknowns by
columns). The same layout serves the CPU and a device, where the arrays are device arrays.
"""
struct ParticleBlocks{V <: AbstractVector{Int}, E <: AbstractVector{Tuple{UInt8, UInt8, Int32}}, F <: AbstractVector{Float64}}
    block_offsets::V
    block_indices::V
    particle_offsets::V
    particle_entries::E
    to_reduced_offsets::V
    to_reduced::E
    from_reduced_offsets::V
    from_reduced::E
    column_offsets::V
    columns::V
    row_offsets::V
    coupled_rows::V
    product_offsets::V
    product_targets::V
    correction_offsets::V
    corrections::F
    particle_solutions::F
end

Adapt.@adapt_structure ParticleBlocks

"""The arrays of `blocks` mapped by `f`, as `ParticleBlocks`."""
map_arrays(f, blocks::ParticleBlocks) = ParticleBlocks((f(getfield(blocks, name)) for name in fieldnames(ParticleBlocks))...)

"""Concatenate per-block vectors into a flat vector and the offsets of the blocks in it."""
function flatten_blocks(per_block, ::Type{T}) where {T}
    offsets = cumsum(vcat(1, length.(per_block)))
    return offsets, collect(T, Iterators.flatten(per_block))
end

"""
    stored_entries(A)

Row and column of each stored entry of the Jacobian `A`, in the order of its stored values. The Jacobian is a
`SparseMatrixCSC` on the CPU and a CSR matrix on a device backend, whose pattern is copied to the host.
"""
function stored_entries(A::SparseMatrixCSC)
    columns = zeros(Int, nnz(A))
    for j in 1:size(A, 2), k in nzrange(A, j)
        columns[k] = j
    end
    return Vector{Int}(rowvals(A)), columns
end

function stored_entries(A::Jutul.StaticCSR.StaticSparsityMatrixCSR)
    rowptr = Vector{Int}(Array(A.rowptr))
    columns = Vector{Int}(Array(A.colval))
    rows = zeros(Int, length(columns))
    for i in 1:size(A, 1), k in rowptr[i]:(rowptr[i + 1] - 1)
        rows[k] = i
    end
    return rows, columns
end

"""
    particle_schur_classification(solver, A, model, storage)

Classify the entries of the Jacobian `A` once, since its pattern does not change: the particle block of every electrode
cell, its couplings to the other unknowns, and the pattern of the reduced matrix. Also find the weights of the reduced
rows, the potentials, and colors of blocks that update disjoint entries of the reduced system. Runs on the host, for
the CPU and the device solver alike.
"""
function particle_schur_classification(solver::ParticleSchurSolver, A, model, storage)
    n = size(A, 1)
    particle = falses(n)
    for (label, submodel) in pairs(model.models)
        haskey(submodel.primary_variables, :ParticleConcentration) || continue
        concentration = setup_subset_residual_map(model, storage, [label], :ParticleConcentration)
        surface = setup_subset_residual_map(model, storage, [label], :SurfaceConcentration)
        # In the equation-major layout the particle equations sit at the positions of their unknowns.
        @assert concentration == setup_subset_equation_map(model, storage, [label], :mass_conservation)
        @assert surface == setup_subset_equation_map(model, storage, [label], :solid_diffusion_bc)
        particle[concentration] .= true
        particle[surface] .= true
        if solver.eliminate_hysteresis && haskey(submodel.primary_variables, :HysteresisState)
            hysteresis = setup_subset_residual_map(model, storage, [label], :HysteresisState)
            @assert hysteresis == setup_subset_equation_map(model, storage, [label], :hysteresis)
            particle[hysteresis] .= true
        end
        if haskey(submodel.primary_variables, :NormalizedSEIThickness)
            thickness = setup_subset_residual_map(model, storage, [label], :NormalizedSEIThickness)
            voltage_drop = setup_subset_residual_map(model, storage, [label], :NormalizedSEIVoltageDrop)
            @assert thickness == setup_subset_equation_map(model, storage, [label], :sei_mass_cons)
            @assert voltage_drop == setup_subset_equation_map(model, storage, [label], :sei_voltage_drop)
            particle[thickness] .= true
            particle[voltage_drop] .= true
        end
    end
    any(particle) || error("The model has no particle unknowns to eliminate.")
    entry_rows, entry_columns = stored_entries(A)
    # The particle unknowns of one cell form one connected group of particle-particle entries, whatever the layout.
    parent = collect(1:n)
    function root(i)
        while parent[i] != i
            parent[i] = parent[parent[i]]
            i = parent[i]
        end
        return i
    end
    for (i, j) in zip(entry_rows, entry_columns)
        particle[i] && particle[j] || continue
        ri, rj = root(i), root(j)
        ri == rj || (parent[ri] = rj)
    end
    groups = Dict{Int, Vector{Int}}()
    for i in findall(particle)
        push!(get!(groups, root(i), Int[]), i)
    end
    blocks = sort!(collect(values(groups)); by = first)
    largest = maximum(length, blocks)
    largest <= 64 || error("A coupled group of $largest particle unknowns is too large for dense elimination.")
    block = zeros(Int, n)
    slot = zeros(Int, n)
    for (b, indices) in enumerate(blocks), (k, i) in enumerate(indices)
        block[i] = b
        slot[i] = k
    end
    reduced = findall(iszero, block)
    position = zeros(Int, n)
    position[reduced] = eachindex(reduced)

    # Sort every entry of A by whether its row and column belong to a particle block. The entries of the blocks are
    # stored compactly, as positions within the block (at most 64) and in A, since the elimination is limited by
    # reading them.
    particle_entries = [Tuple{UInt8, UInt8, Int32}[] for _ in blocks]
    to_reduced = [Tuple{Int, Int, Int}[] for _ in blocks]
    from_reduced = [Tuple{Int, Int, Int}[] for _ in blocks]
    reduced_entries = Tuple{Int, Int, Int}[]
    for (k, (i, j)) in enumerate(zip(entry_rows, entry_columns))
        if block[i] > 0 && block[j] > 0
            push!(particle_entries[block[i]], (slot[i], slot[j], k))
        elseif block[i] > 0
            push!(to_reduced[block[i]], (slot[i], position[j], k))
        elseif block[j] > 0
            push!(from_reduced[block[j]], (position[i], slot[j], k))
        else
            push!(reduced_entries, (position[i], position[j], k))
        end
    end

    # Per block, the reduced columns its equations depend on and the reduced rows that depend on its unknowns.
    columns = [unique(entry[2] for entry in entries) for entries in to_reduced]
    coupled_rows = [unique(entry[1] for entry in entries) for entries in from_reduced]
    to_reduced = [Tuple{UInt8, UInt8, Int32}[(e[1], findfirst(==(e[2]), columns[b]), e[3]) for e in entries] for (b, entries) in enumerate(to_reduced)]
    from_reduced = [Tuple{UInt8, UInt8, Int32}[(findfirst(==(e[1]), coupled_rows[b]), e[2], e[3]) for e in entries] for (b, entries) in enumerate(from_reduced)]

    # The reduced matrix holds A's own entries plus the products of each block's couplings. It is stored by rows, as
    # Jutul's CSR matrices. Column i of its stored transpose holds row i.
    nq = length(reduced)
    I = [e[1] for e in reduced_entries]
    J = [e[2] for e in reduced_entries]
    for b in eachindex(blocks), c in columns[b], r in coupled_rows[b]
        push!(I, r)
        push!(J, c)
    end
    stored_transpose = sparse(J, I, zeros(length(I)), nq, nq)
    function entry_index(i, j)
        range = nzrange(stored_transpose, i)
        k = searchsortedfirst(view(rowvals(stored_transpose), range), j) + first(range) - 1
        @assert rowvals(stored_transpose)[k] == j
        return k
    end
    # Each entry of A between reduced unknowns has its own entry in S; the other entries of S hold only products.
    reduced_targets = [entry_index(e[1], e[2]) for e in reduced_entries]
    order = sortperm(reduced_targets)
    reduced_sources, reduced_targets = Int32[e[3] for e in reduced_entries[order]], reduced_targets[order]
    products_only = setdiff(1:nnz(stored_transpose), reduced_targets)
    product_targets = [vec([entry_index(r, c) for r in coupled_rows[b], c in columns[b]]) for b in eachindex(blocks)]

    block_offsets, block_indices = flatten_blocks(blocks, Int)
    particle_offsets, particle_entries = flatten_blocks(particle_entries, Tuple{UInt8, UInt8, Int32})
    to_reduced_offsets, to_reduced = flatten_blocks(to_reduced, Tuple{UInt8, UInt8, Int32})
    from_reduced_offsets, from_reduced = flatten_blocks(from_reduced, Tuple{UInt8, UInt8, Int32})
    column_offsets, flat_columns = flatten_blocks(columns, Int)
    row_offsets, flat_coupled_rows = flatten_blocks(coupled_rows, Int)
    product_offsets, flat_product_targets = flatten_blocks(product_targets, Int)
    correction_offsets = cumsum(vcat(1, [length(indices) * length(columns[b]) for (b, indices) in enumerate(blocks)]))
    particle_blocks = ParticleBlocks(
        block_offsets, block_indices, particle_offsets, particle_entries, to_reduced_offsets, to_reduced,
        from_reduced_offsets, from_reduced, column_offsets, flat_columns, row_offsets, flat_coupled_rows,
        product_offsets, flat_product_targets, correction_offsets, zeros(last(correction_offsets) - 1), zeros(length(block_indices)),
    )

    # Weight each reduced row by the inverse of its Newton tolerance.
    weights = fill(1.0e3, nq)
    scalings = solver.scalings
    if isnothing(scalings)
        scalings = get_scalings(model, Dict(key => storage[key][:parameters] for key in keys(model.models)))
    end
    for scaling in scalings
        equation_rows = setup_subset_equation_map(model, storage, [scaling.model_label], scaling.equation_label)
        for i in equation_rows
            position[i] > 0 && (weights[position[i]] = 1 / (1.0e-5 * scaling.value))
        end
    end

    potentials = setup_subset_residual_map(model, storage, nothing, :ElectricPotential)
    @assert potentials == setup_subset_equation_map(model, storage, nothing, :charge_conservation)
    potentials = position[potentials]
    # The potential block of S, also by rows: the pattern of its stored transpose holds the positions of its entries
    # among those of S.
    potential_entry_numbers = SparseMatrixCSC(nq, nq, stored_transpose.colptr, stored_transpose.rowval, collect(1.0:nnz(stored_transpose)))[potentials, potentials]

    # Color the blocks such that the blocks of one color couple to disjoint reduced rows. These update disjoint entries of
    # the reduced system, and are eliminated in parallel. Jutul's pattern couples a block also to the rows of the
    # neighboring cells.
    blocks_of_row = [Int[] for _ in 1:nq]
    for (b, rows) in enumerate(coupled_rows), row in rows
        push!(blocks_of_row[row], b)
    end
    color = zeros(Int, length(blocks))
    for (b, rows) in enumerate(coupled_rows)
        taken = Set(color[other] for row in rows for other in blocks_of_row[row])
        color[b] = findfirst(!in(taken), eachindex(blocks))
    end
    return (;
        n, nq, blocks = particle_blocks, nblocks = length(blocks), largest, width = largest + maximum(length, columns) + 1,
        reduced, reduced_sources, reduced_targets, products_only, stored_transpose, weights, potentials,
        potential_entry_numbers, color,
    )
end

"""
    particle_schur_setup(solver, A, model, storage)

The data of the CPU solver for the Jacobian `A` (a `SparseMatrixCSC`): the classification of its entries, the reduced
matrix, the preconditioner and the work arrays.
"""
function particle_schur_setup(solver::ParticleSchurSolver, A::SparseMatrixCSC, model, storage)
    classification = particle_schur_classification(solver, A, model, storage)
    (; n, nq, largest, width, stored_transpose, potentials, potential_entry_numbers, color) = classification
    # The ILU(0) gets a serial view of the storage of S: Jutul's parallel ILU(0) factorizes METIS partitions on their
    # own, which doubled the iterations on 4 fine layers.
    S = Jutul.StaticCSR.StaticSparsityMatrixCSR(stored_transpose; nthreads = Threads.nthreads())
    ilu_matrix = Jutul.StaticCSR.StaticSparsityMatrixCSR(stored_transpose; nthreads = 1)
    entry_numbers = potential_entry_numbers
    potential_matrix = Jutul.StaticCSR.StaticSparsityMatrixCSR(
        SparseMatrixCSC(size(entry_numbers)..., entry_numbers.colptr, entry_numbers.rowval, zeros(nnz(entry_numbers)));
        nthreads = Threads.nthreads(),
    )
    amg_options = NamedTuple(key => value for (key, value) in pairs(solver.amg) if key != :method)
    # The blocks of each color in chunks, one per thread, each with its own buffer for the augmented block system
    # [A_pp A_pq r_p].
    colors = map(1:maximum(color)) do c
        members = findall(==(c), color)
        return collect(Iterators.partition(members, cld(length(members), Threads.nthreads())))
    end
    return merge(
        classification, (;
            S, ilu_matrix, potential_matrix, potential_entries = Int.(nonzeros(entry_numbers)), colors,
            work = [zeros(largest, width) for _ in 1:Threads.nthreads()],
            amg = Jutul.AMGPreconditioner(solver.amg.method; amg_options...), ilu = Jutul.ILUZeroPreconditioner(), last_iterations = Ref(0),
            krylov = Jutul.Krylov.FgmresWorkspace(nq, nq, Vector{Float64}; memory = solver.max_iterations),
            rhs = zeros(nq), weighted_rhs = zeros(nq),
            others = setdiff(1:nq, potentials), potential_residual = zeros(length(potentials)), potential_correction = zeros(length(potentials)),
            remainder = zeros(nq), smoothed = zeros(nq), solution = zeros(n),
            # Cumulative time [s] of each phase, and call counts, for profiling.
            timings = Dict(
                phase => 0.0 for phase in (
                        :assemble, :eliminate, :amg, :ilu, :krylov, :precond, :precond_amg, :precond_product, :precond_ilu,
                        :precond_calls, :recover, :calls, :amg_rebuilds,
                    )
            ),
        ),
    )
end

"""
    apply_reduced_preconditioner!(z, data, v)

Apply the preconditioner of the weighted reduced system to `v`: undo the weights, apply AMG to the potentials, and then
ILU(0) to the remaining residual of the reduced system.
"""
function apply_reduced_preconditioner!(z, data, v)
    (; potentials, others, potential_residual, potential_correction, remainder, smoothed, weights, timings) = data
    start = time_ns()
    # The unweighted residual, in remainder, and its part in the potentials. The AMG cycle and the ILU(0) overwrite
    # their results, which therefore need no clearing.
    Jutul.batch_for(eachindex(remainder)) do i
        remainder[i] = v[i] / weights[i]
    end
    Jutul.batch_for(eachindex(potentials)) do k
        potential_residual[k] = remainder[potentials[k]]
    end
    amg_start = time_ns()
    Jutul.apply!(potential_correction, data.amg, potential_residual)
    amg_stop = time_ns()
    # The AMG correction of the potentials, zero elsewhere, and the residual it leaves.
    Jutul.batch_for(eachindex(potentials)) do k
        z[potentials[k]] = potential_correction[k]
    end
    Jutul.batch_for(eachindex(others)) do k
        z[others[k]] = 0.0
    end
    product_start = time_ns()
    LinearAlgebra.mul!(remainder, data.S, z, -1.0, 1.0)
    product_stop = time_ns()
    ilu_start = time_ns()
    Jutul.apply!(smoothed, data.ilu, remainder)
    ilu_stop = time_ns()
    Jutul.batch_for(eachindex(z)) do i
        z[i] += smoothed[i]
    end
    timings[:precond] += (time_ns() - start) / 1.0e9
    timings[:precond_amg] += (amg_stop - amg_start) / 1.0e9
    timings[:precond_product] += (product_stop - product_start) / 1.0e9
    timings[:precond_ilu] += (ilu_stop - ilu_start) / 1.0e9
    timings[:precond_calls] += 1
    return z
end

"""
    dense_solve!(work, m, k)

Overwrite columns `m + 1` to `m + k` of `work` with the solution of the system whose matrix is the leading `m` by `m`
block of `work`, by Gaussian elimination with partial pivoting. Unlike `lu!`, it allocates nothing, and it also runs
inside a device kernel.
"""
function dense_solve!(work, m, k)
    @inbounds for j in 1:m
        pivot = j
        for i in (j + 1):m
            abs(work[i, j]) > abs(work[pivot, j]) && (pivot = i)
        end
        if pivot != j
            for c in j:(m + k)
                work[j, c], work[pivot, c] = work[pivot, c], work[j, c]
            end
        end
        for i in (j + 1):m
            factor = work[i, j] / work[j, j]
            iszero(factor) && continue
            for c in (j + 1):(m + k)
                work[i, c] -= factor * work[j, c]
            end
        end
    end
    @inbounds for j in m:-1:1
        for c in (m + 1):(m + k)
            work[j, c] /= work[j, j]
        end
        for i in 1:(j - 1)
            factor = work[i, j]
            iszero(factor) && continue
            for c in (m + 1):(m + k)
                work[i, c] -= factor * work[j, c]
            end
        end
    end
    return work
end

"""
    eliminate_block!(work, blocks, b, values, r, reduced_values, rhs)

Eliminate the particle unknowns of block `b`, given the Jacobian entries `values` and the residual `r`: solve the
augmented block system [A_pp A_pq r_p] in `work`, keep the corrections and the particle solution for the recovery, and
subtract the coupling of the eliminated unknowns from the reduced matrix (`reduced_values`) and right-hand side
(`rhs`). Blocks of one color update disjoint entries and are eliminated in parallel, on the CPU threads or as a
device kernel.
"""
function eliminate_block!(work, blocks::ParticleBlocks, b, values, r, reduced_values, rhs)
    index_start = blocks.block_offsets[b]
    m = blocks.block_offsets[b + 1] - index_start
    column_start = blocks.column_offsets[b]
    k = blocks.column_offsets[b + 1] - column_start
    @inbounds begin
        for j in 1:(m + k + 1), i in 1:m
            work[i, j] = zero(eltype(work))
        end
        for e in blocks.particle_offsets[b]:(blocks.particle_offsets[b + 1] - 1)
            i, j, entry = blocks.particle_entries[e]
            work[i, j] = values[entry]
        end
        for e in blocks.to_reduced_offsets[b]:(blocks.to_reduced_offsets[b + 1] - 1)
            i, c, entry = blocks.to_reduced[e]
            work[i, m + c] = values[entry]
        end
        for i in 1:m
            work[i, m + k + 1] = r[blocks.block_indices[index_start + i - 1]]
        end
    end
    dense_solve!(work, m, k + 1)
    # Corrections of the particle unknowns per unit change of each coupled reduced unknown, and for the residual.
    correction_start = blocks.correction_offsets[b]
    @inbounds for i in 1:m
        for c in 1:k
            blocks.corrections[correction_start + (i - 1) + (c - 1) * m] = work[i, m + c]
        end
        blocks.particle_solutions[index_start + i - 1] = work[i, m + k + 1]
    end
    # Subtract the coupling of the eliminated unknowns from the reduced matrix and right-hand side. Most couplings in the
    # pattern are zero, and skipped.
    product_start = blocks.product_offsets[b]
    row_start = blocks.row_offsets[b]
    rows = blocks.row_offsets[b + 1] - row_start
    @inbounds for e in blocks.from_reduced_offsets[b]:(blocks.from_reduced_offsets[b + 1] - 1)
        row, j, entry = blocks.from_reduced[e]
        a = values[entry]
        iszero(a) && continue
        for c in 1:k
            target = blocks.product_targets[product_start + (row - 1) + (c - 1) * rows]
            reduced_values[target] -= a * blocks.corrections[correction_start + (j - 1) + (c - 1) * m]
        end
        rhs[blocks.coupled_rows[row_start + row - 1]] -= a * blocks.particle_solutions[index_start + j - 1]
    end
    return nothing
end

"""
    recover_block!(solution, blocks, b, reduced_solution)

Set the particle unknowns of block `b` in `solution` from the reduced solution.
"""
function recover_block!(solution, blocks::ParticleBlocks, b, reduced_solution)
    index_start = blocks.block_offsets[b]
    m = blocks.block_offsets[b + 1] - index_start
    column_start = blocks.column_offsets[b]
    k = blocks.column_offsets[b + 1] - column_start
    correction_start = blocks.correction_offsets[b]
    @inbounds for i in 1:m
        value = blocks.particle_solutions[index_start + i - 1]
        for c in 1:k
            value -= blocks.corrections[correction_start + (i - 1) + (c - 1) * m] * reduced_solution[blocks.columns[column_start + c - 1]]
        end
        solution[blocks.block_indices[index_start + i - 1]] = value
    end
    return solution
end

function Jutul.linear_solve!(
        sys, solver::ParticleSchurSolver, context, model, storage = nothing, dt = nothing,
        recorder = Jutul.ProgressRecorder(), executor = Jutul.default_executor(); dx = sys.dx, r = sys.r, kwarg...,
    )
    A = sys.jac
    if A isa SparseMatrixCSC
        if isnothing(solver.data) || solver.data.n != size(A, 1)
            solver.data = particle_schur_setup(solver, A, model, storage)
        end
        # The data is passed on as an argument, since the field holding it is not concretely typed.
        return particle_schur_solve!(dx, solver.data, solver, A, r, executor)
    elseif A isa Jutul.StaticCSR.StaticSparsityMatrixCSR && context isa Jutul.KernelAbstractionsContext
        if isnothing(solver.data) || solver.data.n != size(A, 1)
            solver.data = particle_schur_device_setup(solver, A, model, storage, context)
        end
        return particle_schur_device_solve!(dx, solver.data, solver, A, r, context)
    else
        error("ParticleSchurSolver needs a scalar sparse Jacobian on the CPU or on a device backend, not $(typeof(A)).")
    end
end

"""
    particle_schur_solve!(dx, data, solver, A, r, executor)

Set `dx` to -A^-1 r: eliminate the particle blocks of `A`, solve the reduced system, and recover the particle unknowns.
"""
function particle_schur_solve!(dx, data, solver, A, r, executor)
    timings = data.timings
    precond_before = (timings[:precond], timings[:precond_calls])
    values = nonzeros(A)
    S = data.S
    reduced_values = nonzeros(S)
    blocks = data.blocks
    # Thread with Jutul's batch_for, as Jutul's own solvers do, so that these loops share its worker threads.
    t_assemble = @elapsed begin
        (; reduced_sources, reduced_targets, products_only) = data
        Jutul.batch_for(eachindex(reduced_targets)) do e
            reduced_values[reduced_targets[e]] = values[reduced_sources[e]]
        end
        Jutul.batch_for(eachindex(products_only)) do e
            reduced_values[products_only[e]] = 0.0
        end
        data.rhs .= view(r, data.reduced)
    end
    rhs = data.rhs
    t_eliminate = @elapsed for chunks in data.colors
        Jutul.batch_for(eachindex(chunks)) do chunk
            work = data.work[chunk]
            for b in chunks[chunk]
                eliminate_block!(work, blocks, b, values, r, reduced_values, rhs)
            end
        end
    end
    context = Jutul.DefaultContext()
    # Build the AMG hierarchy at the first solve, rebuild it after a slow solve, and else update only its operators.
    full_update = isnothing(data.amg.factor) || data.last_iterations[] > solver.rebuild_iterations
    t_amg = @elapsed begin
        nonzeros(data.potential_matrix) .= view(reduced_values, data.potential_entries)
        if full_update
            Jutul.update_preconditioner!(data.amg, data.potential_matrix, data.potential_residual, context, executor)
        else
            Jutul.partial_update_preconditioner!(data.amg, data.potential_matrix, data.potential_residual, context, executor)
        end
    end
    t_ilu = @elapsed Jutul.update_preconditioner!(data.ilu, data.ilu_matrix, data.rhs, context, executor)
    @. data.weighted_rhs = data.weights * data.rhs
    t_krylov = @elapsed Jutul.Krylov.fgmres!(
        data.krylov, WeightedReducedOperator(S, data.weights), data.weighted_rhs;
        N = ReducedPreconditioner(data), rtol = solver.tolerance, atol = 0.0, itmax = solver.max_iterations, history = true,
    )
    stats = data.krylov.stats
    data.last_iterations[] = stats.niter
    t_recover = @elapsed begin
        solution = data.solution
        reduced_solution = data.krylov.x
        Jutul.batch_for(1:data.nblocks) do b
            recover_block!(solution, blocks, b, reduced_solution)
        end
        solution[data.reduced] .= reduced_solution
        dx .= .-solution
    end
    @assert all(isfinite, dx) "ParticleSchurSolver produced non-finite values."
    for (phase, time) in ((:assemble, t_assemble), (:eliminate, t_eliminate), (:amg, t_amg), (:ilu, t_ilu), (:krylov, t_krylov), (:recover, t_recover))
        timings[phase] += time
    end
    timings[:calls] += 1
    timings[:amg_rebuilds] += full_update
    return Jutul.linear_solve_return(
        stats.solved, stats.niter, stats; prepare = t_assemble + t_eliminate + t_amg + t_ilu,
        precond = timings[:precond] - precond_before[1], precond_count = Int(timings[:precond_calls] - precond_before[2]),
    )
end

"""The preconditioner of the weighted reduced system on a device backend, as an operator for Krylov.jl."""
struct DeviceReducedPreconditioner{D}
    data::D
end

# The steps of apply_reduced_preconditioner!, as broadcasts on the device arrays.
function LinearAlgebra.mul!(z, preconditioner::DeviceReducedPreconditioner, v)
    data = preconditioner.data
    @. data.remainder = v / data.weights
    data.potential_residual .= view(data.remainder, data.potentials)
    Jutul.apply!(data.potential_correction, data.amg, data.potential_residual)
    fill!(z, zero(eltype(z)))
    view(z, data.potentials) .= data.potential_correction
    LinearAlgebra.mul!(data.remainder, data.S, z, -1.0, 1.0)
    data.smoother_residual .= data.remainder
    Jutul.apply!(data.smoothed, data.smoother, data.smoother_residual)
    z .+= data.smoothed
    return z
end

"""
    particle_schur_device_setup(solver, A, model, storage, context)

The data of the solver for a Jacobian `A` on the device backend of `context`: the classification of its entries, done
on the host from its pattern, and the reduced system, the preconditioner and the work arrays on the device. The AMG
of the potentials is Jutul's backend AMG, rebuilt from scratch at a full update (`reuse = :none`: an HMIS hierarchy
rebuilt in place fails on CUDA). On a GPU the ILU(0) of the reduced system is the vendor's (cuSPARSE).
"""
function particle_schur_device_setup(solver::ParticleSchurSolver, A, model, storage, context)
    classification = particle_schur_classification(solver, A, model, storage)
    (; n, nq, largest, width, stored_transpose, potentials, potential_entry_numbers, color) = classification
    to_device(x) = copyto!(similar(A.nzval, eltype(x), size(x)), x)
    backend = context.backend
    csr(pattern) = Jutul.KAPreconditioners.csr_matrix(
        to_device(Vector{Int}(pattern.colptr)), to_device(Vector{Int}(rowvals(pattern))), to_device(zeros(nnz(pattern))),
        size(pattern, 2), size(pattern, 1); backend,
    )
    S = csr(stored_transpose)
    P = csr(potential_entry_numbers)
    # The blocks ordered by color: those of color c are color_blocks[color_offsets[c]:(color_offsets[c + 1] - 1)].
    ncolors = maximum(color)
    members = [findall(==(c), color) for c in 1:ncolors]
    color_offsets = cumsum(vcat(1, length.(members)))
    amg_options = NamedTuple(key => value for (key, value) in pairs(solver.amg) if key != :method)
    smoother = Jutul.is_cpu_backend(context) ? :ilu0 : :vendor_ilu
    return (;
        n, nq, nblocks = classification.nblocks, blocks = map_arrays(to_device, classification.blocks),
        reduced = to_device(classification.reduced), reduced_sources = to_device(Vector{Int}(classification.reduced_sources)),
        reduced_targets = to_device(classification.reduced_targets), products_only = to_device(classification.products_only),
        S, P, potential_entries = to_device(Int.(nonzeros(potential_entry_numbers))),
        weights = to_device(classification.weights), potentials = to_device(potentials),
        color_offsets, color_blocks = to_device(reduce(vcat, members)),
        work = similar(A.nzval, Float64, largest, width, maximum(length, members)),
        amg = Jutul.AMGPreconditioner(solver.amg.method; merge((; reuse = :none), amg_options)...), smoother = Jutul.KASmootherPreconditioner(smoother),
        built = Ref(false), last_iterations = Ref(0),
        krylov = Jutul.Krylov.FgmresWorkspace(nq, nq, typeof(similar(A.nzval, Float64, nq)); memory = solver.max_iterations),
        rhs = to_device(zeros(nq)), weighted_rhs = to_device(zeros(nq)), remainder = to_device(zeros(nq)),
        smoothed = to_device(zeros(nq)), smoother_residual = to_device(zeros(nq)),
        potential_residual = to_device(zeros(length(potentials))), potential_correction = to_device(zeros(length(potentials))),
        solution = to_device(zeros(n)), calls = Ref(0), amg_rebuilds = Ref(0),
    )
end

"""
    particle_schur_device_solve!(dx, data, solver, A, r, context)

Set `dx` to -A^-1 r for a Jacobian on a device backend, every step on the device: the elimination and recovery of the
particle blocks run as kernels (`Jutul.threaded_loop`), one launch per color, and the gathers as broadcasts.
"""
function particle_schur_device_solve!(dx, data, solver, A, r, context)
    values = A.nzval
    reduced_values = nonzeros(data.S)
    view(reduced_values, data.reduced_targets) .= view(values, data.reduced_sources)
    view(reduced_values, data.products_only) .= zero(eltype(reduced_values))
    data.rhs .= view(r, data.reduced)
    (; blocks, work, rhs, color_blocks, color_offsets) = data
    for c in 1:(length(color_offsets) - 1)
        first_position = color_offsets[c]
        Jutul.threaded_loop(color_offsets[c + 1] - first_position, context) do t
            b = color_blocks[first_position + t - 1]
            eliminate_block!(view(work, :, :, t), blocks, b, values, r, reduced_values, rhs)
        end
    end
    host_context = Jutul.DefaultContext()
    executor = Jutul.default_executor()
    # Build the AMG hierarchy at the first solve, rebuild it after a slow solve, and else update only its operators.
    full_update = !data.built[] || data.last_iterations[] > solver.rebuild_iterations
    nonzeros(data.P) .= view(reduced_values, data.potential_entries)
    if full_update
        Jutul.update_preconditioner!(data.amg, data.P, data.potential_residual, host_context, executor)
    else
        Jutul.partial_update_preconditioner!(data.amg, data.P, data.potential_residual, host_context, executor)
    end
    data.built[] = true
    Jutul.update_preconditioner!(data.smoother, data.S, data.smoother_residual, host_context, executor)
    @. data.weighted_rhs = data.weights * data.rhs
    Jutul.Krylov.fgmres!(
        data.krylov, WeightedReducedOperator(data.S, data.weights), data.weighted_rhs;
        N = DeviceReducedPreconditioner(data), rtol = solver.tolerance, atol = 0.0, itmax = solver.max_iterations,
    )
    stats = data.krylov.stats
    data.last_iterations[] = stats.niter
    solution = data.solution
    reduced_solution = data.krylov.x
    Jutul.threaded_loop(data.nblocks, context) do b
        recover_block!(solution, blocks, b, reduced_solution)
    end
    view(solution, data.reduced) .= reduced_solution
    dx .= .-solution
    @assert all(isfinite, dx) "ParticleSchurSolver produced non-finite values."
    data.calls[] += 1
    data.amg_rebuilds[] += full_update
    return Jutul.linear_solve_return(stats.solved, stats.niter, stats)
end
