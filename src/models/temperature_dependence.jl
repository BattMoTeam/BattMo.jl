""" Default reference temperature, used when "ReferenceTemperature" is not given in the "Cell" parameters
"""
const DEFAULT_REFERENCE_TEMPERATURE = 298.15

""" Reference temperature of an active material system, falling back to the default if not set
"""
function get_reference_temperature(system)
    params = system.params
    return haskey(params, :reference_temperature) ? params[:reference_temperature] : DEFAULT_REFERENCE_TEMPERATURE
end

""" Arrhenius model for temperature dependence of diffusion coefficients and reaction rates
"""
@noinline function arrhenius(T, A0, Ea, refT = DEFAULT_REFERENCE_TEMPERATURE)

    R = GAS_CONSTANT
    val = A0 .* exp(-Ea ./ R .* (1.0 ./ T - 1 / refT))
    return val

end

""" Temperature dependence of the electrode diffusion coefficients and reaction rates (model setting
"TemperatureDependence"), stored in the active material parameters and dispatched on
"""
abstract type TemperatureDependence end
struct NoTemperatureDependence <: TemperatureDependence end
struct ArrheniusTemperatureDependence <: TemperatureDependence end

function temperature_dependence(setting)
    if isnothing(setting)
        return NoTemperatureDependence()
    elseif setting == "Arrhenius"
        return ArrheniusTemperatureDependence()
    else
        error("TemperatureDependence \"$setting\" is not recognized. Use \"Arrhenius\" or leave it out.")
    end
end

@inline temperature_dependent(T, A0, Ea, ::ArrheniusTemperatureDependence, refT = DEFAULT_REFERENCE_TEMPERATURE) = arrhenius(T, A0, Ea, refT)
@inline temperature_dependent(T, A0, Ea, ::NoTemperatureDependence, refT = DEFAULT_REFERENCE_TEMPERATURE) = A0
