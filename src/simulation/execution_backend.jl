"""
    resolve_execution_backend(backend)

The KernelAbstractions backend of a simulation, or `nothing` for the default CPU path. `backend` is the
"ExecutionBackend" solver setting ("CPU" or "CUDA") or a KernelAbstractions backend; the KernelAbstractions
CPU backend (`KernelAbstractions.CPU()`) runs the device code path on the CPU, which tests use.
"""
resolve_execution_backend(::Nothing) = nothing

function resolve_execution_backend(name::AbstractString)
    if name == "CPU"
        return nothing
    elseif name == "CUDA"
        return cuda_backend()
    else
        error("ExecutionBackend \"$name\" is not recognized. Use \"CPU\" or \"CUDA\".")
    end
end

resolve_execution_backend(backend) = backend

"""
    cuda_backend()

The CUDA backend. Defined by the CUDA extension of BattMo, which loads with `using CUDA`.
"""
function cuda_backend(arg...)
    error("ExecutionBackend \"CUDA\" needs the CUDA package: run `using CUDA` before solving.")
end

"""
    on_device_backend(model)

True for a model of a simulator transferred to a device backend by `device_simulator`.
"""
on_device_backend(model) = model.context isa Jutul.KernelAbstractionsContext

"""Adaptor for `kernel_argument_compatible`: arrays of isbits elements become isbits placeholders, as device arrays do
when they are passed to a kernel."""
struct ArrayPlaceholderAdaptor end

struct ArrayPlaceholder{T, N}
    size::NTuple{N, Int}
end

Adapt.adapt_storage(::ArrayPlaceholderAdaptor, x::AbstractArray{T, N}) where {T, N} = isbitstype(T) ? ArrayPlaceholder{T, N}(size(x)) : x

"""
    kernel_argument_compatible(x)

True if `x`, with its arrays moved to a device, is a valid kernel argument (isbits).
"""
kernel_argument_compatible(x) = isbits(Adapt.adapt(ArrayPlaceholderAdaptor(), x))

"""
    check_device_support(model)

Throw an error naming every feature of the battery `model` that a device backend does not support: particle diffusion
other than "FullDiffusion", the Chayambuka Butler-Volmer equation (it averages over the whole electrolyte in every
cell), thermal models other than "Decoupled", and parameter functions that cannot be passed to a kernel, such as Python
functions. A Julia parameter function that does not compile for the device, such as one that reads data in a global
constant, fails at its first evaluation instead (`device_compile_error`).
"""
function check_device_support(model::Battery)
    settings = model.settings
    unsupported = String[]
    transport = get(settings, "TransportInSolid", "FullDiffusion")
    transport == "FullDiffusion" || push!(unsupported, "TransportInSolid \"$transport\" (supported: \"FullDiffusion\")")
    butler_volmer = get(settings, "ButlerVolmer", "Standard")
    butler_volmer == "Standard" || push!(unsupported, "ButlerVolmer \"$butler_volmer\" (supported: \"Standard\")")
    thermal = get(settings, "ThermalModel", nothing)
    isnothing(thermal) || thermal == "Decoupled" || push!(unsupported, "ThermalModel \"$thermal\" (supported: \"Decoupled\")")
    for (key, submodel) in pairs(model.multimodel.models)
        submodel.system isa BattMoSystem || continue
        params = submodel.system.params
        for name in keys(params)
            func = params[name]
            func isa Union{Function, AbstractParameterFunction} || continue
            kernel_argument_compatible(func) || push!(unsupported, "parameter function $name of $key: $(typeof(func)) cannot run on a device (a Python function, or a function of host data)")
        end
    end
    isempty(unsupported) || error("The model uses features that ExecutionBackend does not support on a device:\n  " * join(unsupported, "\n  "))
    return nothing
end

"""
    device_compile_error(err, model)

The error to report for `err`, thrown by a simulation of the battery `model` on a device backend. A kernel that the GPU
compiler rejects (`InvalidIRError`) with a Julia parameter function of `model` in its stack trace becomes an error that
names the parameter, gives the reason of the compiler, and says what to do. Any other error is returned as it is.
"""
function device_compile_error(err, model::Battery)
    nameof(typeof(err)) == :InvalidIRError || return err
    text = sprint(showerror, err)
    frames = Set(match.captures[1] for match in eachmatch(r"\[\d+\] (\S+)", text))
    culprits = String[]
    for (key, submodel) in pairs(model.multimodel.models)
        submodel.system isa BattMoSystem || continue
        params = submodel.system.params
        for name in keys(params)
            func = params[name]
            func isa Function || continue
            String(nameof(func)) in frames && push!(culprits, "$name of $key ($(nameof(func)))")
        end
    end
    isempty(culprits) && return err
    reasons = unique(match.match for match in eachmatch(r"Reason: [^\n]*", text))
    return ErrorException(
        "A parameter function cannot run on the device: " * join(culprits, ", ") * ".\n" * join(reasons, "\n") * "\n" *
            "A device kernel reads only its arguments and constants of isbits type, not data in CPU memory such as an " *
            "interpolator or an array in a global constant. Give tabulated data as a table with \"x\" and \"y\" keys, " *
            "which is moved to the device, or write the function in terms of its arguments only."
    )
end

"""
    device_simulator(simulator, backend)

Transfer the simulator of a battery to `backend`. Every submodel except Control is solved fully on the
device. Control (two unknowns, the policy and the controller) is evaluated on the host and assembled into
the device system, as are the cross terms that couple it to the other submodels.
"""
function device_simulator(simulator, backend)
    policy = Dict{Symbol, Jutul.DeviceExecutionMode}(:default => Jutul.SolveFullyOnDevice, :Control => Jutul.AssembleOnDevice)
    return Jutul.transfer_to_backend(simulator, backend; group_execution = policy)
end

"""
    HostLUSolver(use_klu)

Direct linear solver for a Jacobian on a device backend: copy the matrix to the host, factorize it with KLU
(`use_klu`, for P2D models) or UMFPACK, and copy the update back. Both scale the rows of the matrix they
factorize, which BattMo's Jacobians need, so the CSR values are permuted into a CSC copy of the Jacobian
rather than factorizing the transpose that the CSR arrays describe.
"""
mutable struct HostLUSolver
    use_klu::Bool
    factorization::Any
    matrix::Any
    csc_order::Vector{Int}
end

HostLUSolver(use_klu::Bool) = HostLUSolver(use_klu, nothing, nothing, Int[])

function Jutul.linear_solve!(sys, solver::HostLUSolver, arg...; dx = sys.dx_buffer, r = sys.r_buffer, kwarg...)
    A = sys.jac
    values = Array(A.nzval)
    if isnothing(solver.matrix)
        # The CSR arrays are the CSC arrays of the transpose. Transposing it once, with the positions of the
        # values as entries, gives the CSC pattern of the Jacobian and the order of its values.
        n = size(A, 1)
        positions = SparseMatrixCSC(n, n, Vector{Int}(Array(A.rowptr)), Vector{Int}(Array(A.colval)), collect(1:length(values)))
        csc = copy(transpose(positions))
        solver.csc_order = nonzeros(csc)
        solver.matrix = SparseMatrixCSC(n, n, csc.colptr, rowvals(csc), values[solver.csc_order])
        solver.factorization = solver.use_klu ? KLU.klu(solver.matrix) : LinearAlgebra.lu(solver.matrix)
    else
        nonzeros(solver.matrix) .= view(values, solver.csc_order)
        if solver.use_klu
            KLU.klu!(solver.factorization, solver.matrix)
        else
            LinearAlgebra.lu!(solver.factorization, solver.matrix)
        end
    end
    x = solver.factorization \ Array(r)
    copyto!(dx, -x)
    return Jutul.linear_solve_return()
end
