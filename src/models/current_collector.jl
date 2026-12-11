export CurrentCollector

const CurrentCollectorParameters = JutulStorage

struct CurrentCollector{T} <: BattMoSystem where {T <: CurrentCollectorParameters}
    params::T
    # At the moment the following keys are include
    # - density::Real
end

function CurrentCollector(params::CurrentCollectorParameters)
    params = convert_to_immutable_storage(params)
    return CurrentCollector{typeof(params)}(params)
end

function CurrentCollector()
    return CurrentCollector(JutulStorage())
end

const CurrentCollectorModel = SimulationModel{O, S} where {O <: JutulDomain, S <: CurrentCollector}


function Jutul.select_minimum_output_variables!(
        out,
        system::CurrentCollector, model::SimulationModel,
    )
    push!(out, :ElectricPotential)
    return push!(out, :Charge)
end

function Jutul.select_primary_variables!(
        S, system::CurrentCollector, model::SimulationModel,
    )
    return S[:ElectricPotential] = ElectricPotential()
end

function Jutul.select_secondary_variables!(
        S, system::CurrentCollector, model::SimulationModel,
    )
    # S[:TPkGrad_Voltage] = TPkGrad{ElectricPotential}()
    return S[:Charge] = Charge()

end

function Jutul.select_parameters!(
        S,
        system::CurrentCollector,
        model::SimulationModel,
    )

    S[:ElectronicConductivity] = ElectronicConductivity()
    return if hasentity(model.data_domain, BoundaryDirichletFaces())
        if count_active_entities(model.data_domain, BoundaryDirichletFaces()) > 0
            S[:BoundaryVoltage] = BoundaryPotential(:ElectricPotential)
        end
    end

end

function Jutul.select_equations!(
        eqs,
        system::CurrentCollector,
        model::SimulationModel,
    )
    disc = model.domain.discretizations.flow

    return eqs[:charge_conservation] = ConservationLaw(disc, :Charge)

end
