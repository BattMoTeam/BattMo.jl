# # Simulation on a GPU
#
# This example runs a P4D pouch cell on an NVIDIA GPU and on the CPU, and compares the two. It needs the CUDA
# package and a GPU. The first GPU run of a session compiles the kernels.

using BattMo, CUDA, Jutul

# ## A pouch cell with about 150,000 unknowns

cell_parameters = load_cell_parameters(; from_default_set = "xu_2015")
cycling_protocol = load_cycling_protocol(; from_default_set = "cc_discharge")
model_settings = load_model_settings(; from_default_set = "p4d_pouch")
simulation_settings = load_simulation_settings(; from_default_set = "p4d_pouch")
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
