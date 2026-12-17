# 📈 Ramp-Up Model

## Overview

In battery cell simulations, **current ramping** is an essential strategy to prevent non-physical transients and numerical instability that can arise from abrupt current steps. Applying a current instantaneously can introduce high-frequency artifacts or convergence issues in certain electrochemical and thermal models. To avoid this, a smooth transition from 0 to the target current is often applied, known as a *ramp-up*.

---

## Why Use a Ramp-Up?

- **Physical realism**: In real-world systems, power electronics and control loops rarely apply a step input instantly. A ramp reflects this behavior more accurately.
- **Numerical stability**: Sudden changes in current can lead to instability or oscillations in the solver, particularly for tightly coupled electrochemical-thermal systems.

---

## Implementation in the Simulation

Our implementation uses a **sinusoidal ramp function**, providing a smooth, differentiable curve that avoids sharp discontinuities.
The user can choose to use the ramp up function in their simulation by setting the following model setting:

```JSON
{"RampUp": "Sinusoidal"}
``` 

## Ramps at control step transitions

The ramp is applied at the start of every current, voltage and rest control step, not only at the start of the simulation. The target of the step goes smoothly from the value at the end of the previous step to the value of the new step:

- a current step ramps its current from the current at the switch (zero at the start of the simulation),
- a rest step ramps the current down to zero,
- a voltage step, such as the constant voltage phase of a CCCV protocol, ramps its voltage from the voltage at the switch. A voltage step that starts the simulation is not ramped.

The duration of each ramp is set by `RampUpTime` in the simulation settings, and `RampUpSteps` gives the number of time steps used to resolve it. While a ramp is running, end conditions on the rate of change of current or voltage (`CurrentChangeLimit`, `VoltageChangeLimit`) are not checked, since the change rate then reflects the ramp rather than the cell.
