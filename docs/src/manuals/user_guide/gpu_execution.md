# GPU execution

A P4D simulation can run on an NVIDIA GPU. The state, the secondary variables, the equations, the cross terms, the
Jacobian assembly, the linear solve and the Newton update then run on the GPU. The control model (two unknowns, the
cycling protocol and its switching logic) stays on the CPU, as do the time stepping and the output. The results agree
with the CPU run up to round-off; in the tested pouch, jelly-roll and P2D cases, with the same time steps and Newton
iterations and voltages within about 1e-9 V.

```julia
using BattMo, CUDA

cell_parameters = load_cell_parameters(; from_default_set = "xu_2015")
cycling_protocol = load_cycling_protocol(; from_default_set = "cc_discharge")
model_settings = load_model_settings(; from_default_set = "p4d_pouch")
simulation_settings = load_simulation_settings(; from_default_set = "p4d_pouch")
simulation_settings["ElectrodeWidthGridPoints"] = 40
simulation_settings["ElectrodeLengthGridPoints"] = 40

sim = Simulation(LithiumIonBattery(; model_settings), cell_parameters, cycling_protocol; simulation_settings)
output = solve(sim; execution_backend = "CUDA")
```

The keyword `execution_backend` overrides the solver setting `"ExecutionBackend"` (`"CPU"`, the default, or
`"CUDA"`). The CUDA support is a package extension: it is loaded with `using CUDA`. The simulation is built on the CPU
as usual and moved to the GPU by `solve`.

## Linear solver

The linear solver method `"ParticleSchur"`, the default for P4D models, runs entirely on the GPU: the elimination of
the particle unknowns, an algebraic multigrid preconditioner for the potentials, the cuSPARSE ILU(0) of the reduced
system, and FGMRES. On the GPU, the multigrid hierarchy is rebuilt after a solve that took more than 50 FGMRES
iterations (20 on the CPU), since a rebuild costs as much as about 100 iterations. The method `"Direct"` factorizes the
Jacobian on the CPU at every Newton iteration; it is correct, but slow for large models. The method `"Iterative"` is
not supported on the GPU.

## When to use it

Every Newton iteration on the GPU has a fixed cost, from launching its kernels, whatever the size of the model. The GPU
is therefore meant for large P4D models, of the order of 100,000 unknowns and more; smaller models run faster on the
CPU. P2D models are far too small: use the CPU, also for calibration. The first time step of a GPU run compiles the
kernels, which can take a minute.

## Supported models

The GPU runs lithium-ion models with full particle diffusion (`"TransportInSolid": "FullDiffusion"`), the standard
Butler-Volmer equation, with or without SEI, with all cycling protocols, both flow discretizations, and with the
`"Decoupled"` thermal model or none. Before moving a simulation to the GPU, `solve` checks the model and names the
features it does not support:

- the model without particle diffusion,
- the Chayambuka Butler-Volmer equation, which uses averages over the whole electrolyte in every cell,
- the `"Sequential"` and `"Coupled"` thermal models,
- parameter functions that cannot run on the GPU: functions written in Python, and Julia functions that hold data in
  CPU memory (closures over arrays or mutable objects).

Parameter functions given as numbers, tables, expressions, or Julia functions of their arguments run on the GPU. Tables
read from JSON files run as they are.

A Julia function that cannot be compiled for the GPU fails at its first evaluation. The error names the parameter and
gives the reason from the GPU compiler. The check before the transfer cannot detect these functions:

- a function that reads data in CPU memory through a global constant, such as a file that tabulates an open-circuit
  potential, builds an interpolator of the table in a constant, and evaluates it in the function,
- a function that allocates arrays or prints.

Give tabulated data as a table with `"x"` and `"y"` keys instead of a function that interpolates it. BattMo moves the
arrays of a table to the GPU and interpolates it in the same way, linearly in the stoichiometry for an active material
and in the concentration for the electrolyte.

## Tabulated parameters

A measured open-circuit potential is often tabulated against the stoichiometry. On the GPU, give it as a table, here the
graphite of `xu_2015`. In a parameter file:

```json
"OpenCircuitPotential": {
    "x": [0.001, 0.05, 0.1, ..., 0.999],
    "y": [1.223, 0.326, 0.217, ..., 0.006]
}
```

or in Julia, with the stoichiometry `x` and the potential `y` as vectors:

```julia
cell_parameters["NegativeElectrode"]["ActiveMaterial"]["OpenCircuitPotential"] = Dict("x" => x, "y" => y)
```

Do not give it as a function that interpolates a table held in a global constant:

```julia
const GRAPHITE_OCP = Jutul.get_1d_interpolator(x, y; cap_endpoints = false)
graphite_ocp(c, T, refT, cmax) = GRAPHITE_OCP(c / cmax)
```

That function runs on the CPU, but its table stays in CPU memory, where a GPU kernel cannot read it. The table input
interpolates the same points in the same way, and its arrays are moved to the GPU with the rest of the model.

Hooks that read the simulator storage during a GPU run see the GPU arrays of all submodels except the control model.
The `logger` and `hook` keywords of `solve` get the simulator on the GPU.
