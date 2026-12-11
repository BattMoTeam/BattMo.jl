module BattMoCUDAExt

using BattMo
using CUDA

# The backend of the "ExecutionBackend" solver setting "CUDA".
function BattMo.cuda_backend()
    CUDA.functional() || error("ExecutionBackend \"CUDA\" needs a functional CUDA installation and an NVIDIA GPU.")
    return CUDA.CUDABackend()
end

end
