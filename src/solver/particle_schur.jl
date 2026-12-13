# Linear solver for P2D and P4D models that eliminates the cell-local unknowns of every electrode cell exactly, solves
# the remaining system iteratively, and recovers the eliminated unknowns. The default for P4D models.

export ParticleSchurSolver

"""
    ParticleSchurSolver(; tolerance = 1.0e-6, max_iterations = 50, rebuild_iterations = 20, amg = (; method = :hmis, aggressive_levels = 1), eliminate_hysteresis = true)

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
times 1e-5, and 1e-3 for the control), so that `tolerance` applies alike to equations of very different size. Its right
preconditioner, built on the unweighted reduced matrix, applies AMG (`amg`, options of `Jutul.AMGPreconditioner`) to the
charge conservation of all potentials and then ILU(0) to the whole reduced system, as `BatteryGeneralPreconditioner`
does in its block mode. The AMG hierarchy is built once and rebuilt only after a solve that took more than
`rebuild_iterations` iterations; otherwise only its operators are updated. A tolerance of 1e-4 with a rebuild after 20
iterations kept the Newton iterations of a direct solver on P4D pouch and jelly-roll cells, with and without SEI. The
default tolerance is 1e-6: on a P4D strip with SEI and a lithium loss that depends steeply on the surface
stoichiometry, 1e-4 stopped where 1e-6 matched the direct solver (to 1e-7 mV in the median) and ran faster.
The particle blocks and the products with the reduced matrix run in parallel on the Julia threads; the ILU(0) is serial.
"""
mutable struct ParticleSchurSolver
    tolerance::Float64
    max_iterations::Int
    rebuild_iterations::Int
    amg::NamedTuple
    eliminate_hysteresis::Bool
    data::Any
end

function ParticleSchurSolver(; tolerance = 1.0e-6, max_iterations = 50, rebuild_iterations = 20, amg = (; method = :hmis, aggressive_levels = 1), eliminate_hysteresis = true)
    return ParticleSchurSolver(tolerance, max_iterations, rebuild_iterations, amg, eliminate_hysteresis, nothing)
end

"""The reduced matrix weighted row by row, as an operator for Krylov.jl."""
struct WeightedReducedOperator{M}
    matrix::M
    weights::Vector{Float64}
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
    particle_schur_setup(solver, A, model, storage)

Classify the entries of the Jacobian `A` once, since its pattern does not change: the particle block of every electrode
cell, its couplings to the other unknowns, and the pattern of the reduced matrix. Also set up the weights and the
preconditioner of the reduced system.
"""
function particle_schur_setup(solver::ParticleSchurSolver, A::SparseMatrixCSC, model, storage)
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
    # The particle unknowns of one cell form one connected group of particle-particle entries, whatever the layout.
    parent = collect(1:n)
    function root(i)
        while parent[i] != i
            parent[i] = parent[parent[i]]
            i = parent[i]
        end
        return i
    end
    rows = rowvals(A)
    for j in findall(particle), k in nzrange(A, j)
        i = rows[k]
        particle[i] || continue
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
    for j in 1:n, k in nzrange(A, j)
        i = rows[k]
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
    # Jutul's CSR matrix, whose products run on the Julia threads. Column i of its stored transpose holds row i. The
    # ILU(0) gets a serial view of the same storage: Jutul's parallel ILU(0) factorizes METIS partitions on their own,
    # which doubled the iterations on 4 fine layers.
    nq = length(reduced)
    I = [e[1] for e in reduced_entries]
    J = [e[2] for e in reduced_entries]
    for b in eachindex(blocks), c in columns[b], r in coupled_rows[b]
        push!(I, r)
        push!(J, c)
    end
    stored_transpose = sparse(J, I, zeros(length(I)), nq, nq)
    S = Jutul.StaticCSR.StaticSparsityMatrixCSR(stored_transpose; nthreads = Threads.nthreads())
    ilu_matrix = Jutul.StaticCSR.StaticSparsityMatrixCSR(stored_transpose; nthreads = 1)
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
    products_only = setdiff(1:nnz(S), reduced_targets)
    product_targets = [[entry_index(r, c) for r in coupled_rows[b], c in columns[b]] for b in eachindex(blocks)]

    # Weight each reduced row by the inverse of its Newton tolerance.
    weights = fill(1.0e3, nq)
    parameters = Dict(key => storage[key][:parameters] for key in keys(model.models))
    for scaling in get_scalings(model, parameters)
        equation_rows = setup_subset_equation_map(model, storage, [scaling.model_label], scaling.equation_label)
        for i in equation_rows
            position[i] > 0 && (weights[position[i]] = 1 / (1.0e-5 * scaling.value))
        end
    end

    potentials = setup_subset_residual_map(model, storage, nothing, :ElectricPotential)
    @assert potentials == setup_subset_equation_map(model, storage, nothing, :charge_conservation)
    potentials = position[potentials]
    # The potential block of S, also by rows, and the positions of its entries among those of S.
    entry_numbers = SparseMatrixCSC(nq, nq, stored_transpose.colptr, stored_transpose.rowval, collect(1.0:nnz(S)))[potentials, potentials]
    potential_matrix = Jutul.StaticCSR.StaticSparsityMatrixCSR(
        SparseMatrixCSC(size(entry_numbers)..., entry_numbers.colptr, entry_numbers.rowval, zeros(nnz(entry_numbers)));
        nthreads = Threads.nthreads(),
    )
    amg_options = NamedTuple(key => value for (key, value) in pairs(solver.amg) if key != :method)

    # Color the blocks such that the blocks of one color couple to disjoint reduced rows. These update disjoint entries of
    # the reduced system, and are eliminated in parallel, each chunk of blocks with its own buffer for the augmented block
    # system [A_pp A_pq r_p]. Jutul's pattern couples a block also to the rows of the neighboring cells.
    blocks_of_row = [Int[] for _ in 1:nq]
    for (b, rows) in enumerate(coupled_rows), row in rows
        push!(blocks_of_row[row], b)
    end
    color = zeros(Int, length(blocks))
    for (b, rows) in enumerate(coupled_rows)
        taken = Set(color[other] for row in rows for other in blocks_of_row[row])
        color[b] = findfirst(!in(taken), eachindex(blocks))
    end
    colors = map(1:maximum(color)) do c
        members = findall(==(c), color)
        return collect(Iterators.partition(members, cld(length(members), Threads.nthreads())))
    end
    width = largest + maximum(length, columns) + 1
    return (;
        n, blocks, reduced, particle_entries, to_reduced, from_reduced, columns, coupled_rows, reduced_sources,
        reduced_targets, products_only, product_targets, S, ilu_matrix, weights, potentials, potential_matrix,
        potential_entries = Int.(nonzeros(entry_numbers)), colors, work = [zeros(largest, width) for _ in 1:Threads.nthreads()],
        amg = Jutul.AMGPreconditioner(solver.amg.method; amg_options...), ilu = Jutul.ILUZeroPreconditioner(), last_iterations = Ref(0),
        krylov = Jutul.Krylov.FgmresWorkspace(nq, nq, Vector{Float64}; memory = solver.max_iterations),
        corrections = [zeros(length(indices), length(columns[b])) for (b, indices) in enumerate(blocks)],
        particle_solutions = [zeros(length(indices)) for indices in blocks], rhs = zeros(nq), weighted_rhs = zeros(nq),
        others = setdiff(1:nq, potentials), potential_residual = zeros(length(potentials)), potential_correction = zeros(length(potentials)),
        remainder = zeros(nq), smoothed = zeros(nq), solution = zeros(n),
        # Cumulative time [s] of each phase, and call counts, for profiling.
        timings = Dict(
            phase => 0.0 for phase in (
                    :assemble, :eliminate, :amg, :ilu, :krylov, :precond, :precond_amg, :precond_product, :precond_ilu,
                    :precond_calls, :recover, :calls, :amg_rebuilds,
                )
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
    Jutul.Polyester.@batch for i in eachindex(remainder)
        remainder[i] = v[i] / weights[i]
    end
    Jutul.Polyester.@batch for k in eachindex(potentials)
        potential_residual[k] = remainder[potentials[k]]
    end
    amg_start = time_ns()
    Jutul.apply!(potential_correction, data.amg, potential_residual)
    amg_stop = time_ns()
    # The AMG correction of the potentials, zero elsewhere, and the residual it leaves.
    Jutul.Polyester.@batch for k in eachindex(potentials)
        z[potentials[k]] = potential_correction[k]
    end
    Jutul.Polyester.@batch for k in eachindex(others)
        z[others[k]] = 0.0
    end
    product_start = time_ns()
    LinearAlgebra.mul!(remainder, data.S, z, -1.0, 1.0)
    product_stop = time_ns()
    ilu_start = time_ns()
    Jutul.apply!(smoothed, data.ilu, remainder)
    ilu_stop = time_ns()
    Jutul.Polyester.@batch for i in eachindex(z)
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
block of `work`, by Gaussian elimination with partial pivoting. Unlike `lu!`, it allocates nothing.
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
    eliminate_particle_blocks!(data, blocks, work, values, r)

Eliminate the particle unknowns of `blocks` from the reduced matrix and right-hand side, given the Jacobian entries
`values` and the residual `r`, and keep their corrections and solutions for the recovery. `work` is the buffer for the
augmented block system.
"""
function eliminate_particle_blocks!(data, blocks, work, values, r)
    reduced_values = nonzeros(data.S)
    for b in blocks
        indices = data.blocks[b]
        m = length(indices)
        k = length(data.columns[b])
        fill!(view(work, 1:m, 1:(m + k + 1)), 0.0)
        for (i, j, entry) in data.particle_entries[b]
            work[i, j] = values[entry]
        end
        for (i, c, entry) in data.to_reduced[b]
            work[i, m + c] = values[entry]
        end
        for (i, index) in enumerate(indices)
            work[i, m + k + 1] = r[index]
        end
        dense_solve!(work, m, k + 1)
        # Corrections of the particle unknowns per unit change of each coupled reduced unknown, and for the residual.
        correction = data.corrections[b]
        particle_solution = data.particle_solutions[b]
        for i in 1:m
            for c in 1:k
                correction[i, c] = work[i, m + c]
            end
            particle_solution[i] = work[i, m + k + 1]
        end
        # Subtract the coupling of the eliminated unknowns from the reduced matrix and right-hand side. Most couplings in
        # the pattern are zero, and skipped.
        targets = data.product_targets[b]
        coupled_rows = data.coupled_rows[b]
        for (row, j, entry) in data.from_reduced[b]
            a = values[entry]
            iszero(a) && continue
            for c in 1:k
                reduced_values[targets[row, c]] -= a * correction[j, c]
            end
            data.rhs[coupled_rows[row]] -= a * particle_solution[j]
        end
    end
    return nothing
end

"""
    recover_particle_unknowns!(solution, data, b, reduced_solution)

Set the particle unknowns of block `b` in `solution` from the reduced solution.
"""
function recover_particle_unknowns!(solution, data, b, reduced_solution)
    particle_solution = data.particle_solutions[b]
    correction = data.corrections[b]
    columns = data.columns[b]
    for (k, i) in enumerate(data.blocks[b])
        value = particle_solution[k]
        for (c, column) in enumerate(columns)
            value -= correction[k, c] * reduced_solution[column]
        end
        solution[i] = value
    end
    return solution
end

function Jutul.linear_solve!(
        sys, solver::ParticleSchurSolver, context, model, storage = nothing, dt = nothing,
        recorder = Jutul.ProgressRecorder(), executor = Jutul.default_executor(); dx = sys.dx, r = sys.r, kwarg...,
    )
    A = sys.jac
    A isa SparseMatrixCSC || error("ParticleSchurSolver needs a scalar sparse Jacobian, not $(typeof(A)).")
    if isnothing(solver.data) || solver.data.n != size(A, 1)
        solver.data = particle_schur_setup(solver, A, model, storage)
    end
    # The data is passed on as an argument, since the field holding it is not concretely typed.
    return particle_schur_solve!(dx, solver.data, solver, A, r, executor)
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
    # Thread with Polyester, as Jutul's assembly and the AMG do: their Polyester workers keep the threads busy for a
    # while after each loop, which delays tasks of Threads.@threads by several milliseconds.
    t_assemble = @elapsed begin
        (; reduced_sources, reduced_targets, products_only) = data
        Jutul.Polyester.@batch for e in eachindex(reduced_targets)
            reduced_values[reduced_targets[e]] = values[reduced_sources[e]]
        end
        Jutul.Polyester.@batch for e in eachindex(products_only)
            reduced_values[products_only[e]] = 0.0
        end
        data.rhs .= view(r, data.reduced)
    end
    t_eliminate = @elapsed for chunks in data.colors
        Jutul.Polyester.@batch for chunk in eachindex(chunks)
            eliminate_particle_blocks!(data, chunks[chunk], data.work[chunk], values, r)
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
        Jutul.Polyester.@batch for b in eachindex(data.blocks)
            recover_particle_unknowns!(data.solution, data, b, data.krylov.x)
        end
        data.solution[data.reduced] .= data.krylov.x
        dx .= .-data.solution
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
