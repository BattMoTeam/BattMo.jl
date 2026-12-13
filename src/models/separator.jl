export Separator

const SeparatorParameters = JutulStorage

struct Separator <: BattMoSystem
    params::SeparatorParameters
    #
    # - bruggeman
    # - effective_thermal_conductivity
    # - effective_volumetric_heat_capacity
    # - density
end

const SeparatorModel = SimulationModel{<:Any, <:Separator, <:Any, <:Any}
