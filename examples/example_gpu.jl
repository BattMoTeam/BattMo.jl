# # Simulation on a GPU
#
# This example runs a P4D pouch cell on an NVIDIA GPU and on the CPU, and compares the two, without and with OCP
# hysteresis. It needs the CUDA package and a GPU. The first GPU run of a session compiles the kernels.

using BattMo, CUDA, Jutul

# ## Parameter set
#
# "xu_2015" (LFP/graphite) or "chen_2020" (NMC811/graphite-SiOx).

parameter_set = "xu_2015"

# ## A pouch cell with about 150,000 unknowns
#
# Chen 2020 describes a cylindrical cell, so it takes the pouch geometry and current collectors of Xu 2015.

cell_parameters = load_cell_parameters(; from_default_set = parameter_set)
if parameter_set == "chen_2020"
    pouch = load_cell_parameters(; from_default_set = "xu_2015")
    for key in ("ElectrodeWidth", "ElectrodeLength", "TabsOnSameSide", "TabLength", "TabWidth", "ElectrodeGeometricSurfaceArea", "NumberOfLayersInParallel")
        cell_parameters["Cell"][key] = pouch["Cell"][key]
    end
    for electrode in ("NegativeElectrode", "PositiveElectrode")
        cell_parameters[electrode]["CurrentCollector"] = deepcopy(pouch[electrode]["CurrentCollector"])
    end
end
cycling_protocol = load_cycling_protocol(; from_default_set = "cc_discharge")
model_settings = load_model_settings(; from_default_set = "p4d_pouch")
simulation_settings = load_simulation_settings(; from_default_set = "p4d_pouch")
# A finer in-plane mesh than the default 10 x 10: a GPU only pays off for large systems.
simulation_settings["ElectrodeWidthGridPoints"] = 40
simulation_settings["ElectrodeLengthGridPoints"] = 40
model = LithiumIonBattery(; model_settings)

# ## Solve on the CPU and on the GPU
#
# The simulation is set up on the CPU in both cases; `solve` moves it to the GPU.

sim_cpu = Simulation(model, cell_parameters, cycling_protocol; simulation_settings)
time_cpu = @elapsed output_cpu = solve(sim_cpu; info_level = -1)

sim_gpu = Simulation(model, cell_parameters, cycling_protocol; simulation_settings)
time_gpu = @elapsed output_gpu = solve(sim_gpu; info_level = -1, execution_backend = "CUDA")

# ## Compare

voltage_cpu = output_cpu.time_series["Voltage"]
voltage_gpu = output_gpu.time_series["Voltage"]
stats_cpu = Jutul.report_stats(output_cpu.jutul_output.reports)
stats_gpu = Jutul.report_stats(output_gpu.jutul_output.reports)
println("CPU: $(round(time_cpu; digits = 1)) s, $(stats_cpu.newtons) Newton iterations")
println("GPU: $(round(time_gpu; digits = 1)) s, $(stats_gpu.newtons) Newton iterations")
println("Largest voltage difference: $(maximum(abs.(voltage_cpu .- voltage_gpu))) V")

# ## With OCP hysteresis
#
# The OCP of the negative electrode gets two branches, 10 mV below and above it, and the electrode starts on the
# lithiation branch, so that its hysteresis state moves during the discharge. The branches are tables of the
# stoichiometry, sampled from the OCP that the model of the chosen parameter set uses, and the GPU evaluates them like
# the OCP itself.

negative_ocp = sim_cpu.model.multimodel[:NegativeElectrodeActiveMaterial].system[:ocp_func]
hysteresis_parameters = deepcopy(cell_parameters)
negative = hysteresis_parameters["NegativeElectrode"]["ActiveMaterial"]
cmax = negative["MaximumConcentration"]
stoichiometry = collect(range(0.0, 1.0; length = 501))
ocp = [negative_ocp(x * cmax, 298.15, 298.15, cmax) for x in stoichiometry]
negative["OpenCircuitPotentialLithiation"] = Dict("x" => stoichiometry, "y" => ocp .- 0.01)
negative["OpenCircuitPotentialDelithiation"] = Dict("x" => stoichiometry, "y" => ocp .+ 0.01)
negative["HysteresisDecayRateLithiation"] = 100.0
negative["HysteresisDecayRateDelithiation"] = 100.0

hysteresis_protocol = deepcopy(cycling_protocol)
hysteresis_protocol["InitialHysteresisStateNegativeElectrode"] = -1.0
hysteresis_settings = deepcopy(model_settings)
hysteresis_settings["OCPHysteresis"] = "OneState"
hysteresis_model = LithiumIonBattery(; model_settings = hysteresis_settings)

hysteresis_cpu = solve(Simulation(hysteresis_model, hysteresis_parameters, hysteresis_protocol; simulation_settings); info_level = -1)
hysteresis_gpu = solve(Simulation(hysteresis_model, hysteresis_parameters, hysteresis_protocol; simulation_settings); info_level = -1, execution_backend = "CUDA")

h = hysteresis_gpu.states["NegativeElectrode"]["ActiveMaterial"]["HysteresisState"]
println("With hysteresis: state from $(minimum(filter(isfinite, h[1, :]))) to $(maximum(filter(isfinite, h[end, :])))")
println("Largest voltage difference: $(maximum(abs.(hysteresis_cpu.time_series["Voltage"] .- hysteresis_gpu.time_series["Voltage"]))) V")
