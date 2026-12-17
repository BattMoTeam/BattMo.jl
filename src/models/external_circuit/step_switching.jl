#######################################################################################################################
# Step switching
#
# During a simulation, the controller moves through the control steps of the protocol. At each Newton iteration, the
# quantities monitored by the terminations are updated, the controller decides whether to switch to the next control
# step, and the target of the control equation is set. When a time step has converged, check_constraints checks that
# the switch happened within the termination region, and otherwise makes the Newton iterations continue (eventually
# cutting the time step).
#######################################################################################################################


"""
Update the controller: first the control step, then the target of the control equation.
"""
function update_controller!(state, state0, protocol::ControlProtocol, dt)

    update_control_step!(state, state0, protocol, dt)

    # Only current steps given as C-rates set this flag
    state.Controller.target_is_c_rate = false

    return update_control_target!(state, state0, state.Controller.step)

end


"""
This function is called at each Newton iteration. It updates the quantities monitored by the terminations and decides
if the control switches to the next control step.

The control only switches if the previous converged state has already entered the termination region of the control
step. Within a time step, a switch is not reverted, to avoid oscillations. The in-step constraint check (see
check_constraints) cuts the time step when a converged state has gone past the termination region, so that the switch
happens within the termination region.
"""
function update_control_step!(state, state0, protocol::ControlProtocol, dt)

    controller = state[:Controller]
    controller0 = state0[:Controller]

    voltage = only(value(state[:ElectricPotential]))
    current = only(value(state[:Current]))
    voltage_0 = only(value(state0[:ElectricPotential]))
    current_0 = only(value(state0[:Current]))

    controller.time = controller0.time + dt
    controller.state_of_charge = compute_state_of_charge(controller0.state_of_charge, dt, protocol.rated_capacity, current)
    controller.dIdt = dt > 0 ? (abs(current) - abs(current_0)) / dt : 0.0
    controller.dEdt = dt > 0 ? (voltage - voltage_0) / dt : 0.0
    controller.current = current
    controller.voltage = voltage

    switch = false
    next_step_count = controller0.step_count + 1

    if !experiment_is_finished(protocol, controller0)

        termination = controller0.step.termination

        if group_time_is_up(protocol, controller0)
            # The duration of the group of the step ran out in the previous time step (the time stepping lands on its
            # end, see time_stepping.jl). The control continues with the first step after the group.
            switch = true
            next_step_count = step_count_after_group(protocol, controller0)

        elseif is_last_control_step(protocol, controller0)
            # Nothing follows the last control step. Like the other steps, it ends within its termination region (see
            # last_step_is_overshot), and the simulation stops with the first converged state that reaches its limit
            # (see experiment_has_ended). The control is therefore not switched.
            switch = false

        elseif !get_status_on_termination_region(termination, state0).before_termination_region
            # We entered the termination region in the previous time step. We consider switching control.
            if controller.step_count == controller0.step_count
                # The control has not changed in this time step. We switch if we are past the termination region.
                switch = get_status_on_termination_region(termination, state).after_termination_region
            else
                # The control has already been switched in a previous Newton iteration. We do not switch back to avoid
                # oscillations. We are anyway within the given tolerance for the control.
                switch = true
            end
        end
    end

    set_control_step!(controller, controller0, protocol, switch ? next_step_count : controller0.step_count)

    return nothing
end


function set_control_step!(controller, controller0, protocol::ControlProtocol, step_count)

    number_of_steps = length(protocol.steps)

    if step_count == controller0.step_count
        # The control step is kept
        controller.step = controller0.step
        controller.step_index = controller0.step_index
        controller.cycle_count = controller0.cycle_count
        controller.step_start_time = controller0.step_start_time
        controller.step_start_current = controller0.step_start_current
        controller.step_start_voltage = controller0.step_start_voltage
        controller.group_start_time = controller0.group_start_time

    elseif step_count < number_of_steps
        # Switch to the next control step (or, when a group has run out of time, to the first step after the group).
        # The current and voltage at the switch are the start of the ramp up of the new step, see ramped_target.
        index = step_count + 1
        controller.step = protocol.steps[index]
        controller.step_index = protocol.step_indices[index]
        controller.cycle_count = protocol.cycle_counts[index]
        controller.step_start_time = controller0.time
        controller.step_start_current = controller0.current
        controller.step_start_voltage = controller0.voltage
        # Entering a group by its first step starts the group time
        controller.group_start_time = protocol.group_first[index] == index ? controller0.time : controller0.group_start_time

    else
        # The last control step has terminated. We keep its control for this time step and flag the end of the
        # experiment by setting step_count past the last step. The simulation stops with this state, see
        # experiment_has_ended.
        controller.step = controller0.step
        controller.step_index = controller0.step_index
        controller.cycle_count = protocol.final_cycle_count
        controller.step_start_time = controller0.step_start_time
        controller.step_start_current = controller0.step_start_current
        controller.step_start_voltage = controller0.step_start_voltage
        controller.group_start_time = controller0.group_start_time
    end

    controller.step_count = step_count

    return controller
end


"""
Coulomb counting of the state of charge, with the rated capacity in Ah. The current is positive for discharge.
"""
function compute_state_of_charge(
        previous_state_of_charge::Real,
        dt::Real,
        rated_capacity::Real,
        current::Real;
        η_chg::Real = 1.0,
        η_dis::Real = 1.0,
    )

    # Choose efficiency based on the sign convention: I>0 discharge, I<0 charge
    η = current >= 0 ? η_dis : η_chg

    # Coulomb counting update; 3600 converts Ah to As
    soc_next = previous_state_of_charge - (η * current * dt) / (3600.0 * rated_capacity)

    # Clamp to physical bounds
    return clamp(soc_next, 0.0, 1.0)
end


"""
When a time step has converged, the converged state may not fulfill the requirements of the control: it can be past
the termination region of the control step, meaning that the control should have switched, or the control has switched
but the state is not before the termination region of the new step. In these cases, check_constraints returns false
and the Newton iterations continue. If the control cannot switch in this time step, the time step is eventually cut.
In this way, the switches happen within the termination regions. This function is used as global convergence check.
"""
function check_constraints(model, storage)

    protocol = model[:Control].system.protocol

    state, state0 = control_states(storage, model)
    controller = state[:Controller]
    controller0 = state0[:Controller]

    if controller.step_count == controller0.step_count
        if is_last_control_step(protocol, controller)
            # The control cannot switch, so more Newton iterations would not help. A state past the termination
            # region of the last step is rejected after convergence instead, see last_step_is_overshot.
            return true
        end
        # The control has not switched: the state should not be past the termination region of the step
        return !get_constraint_status(controller.step.termination, state).after_termination_region
    elseif !experiment_is_finished(protocol, controller)
        # The control has switched: the state should be before the termination region of the new step
        return get_constraint_status(controller.step.termination, state).before_termination_region
    else
        return true
    end

end


"""
	last_step_is_overshot(protocol, controller, state)

Whether the converged `state` is past the termination region of the last control step. The time step is then cut (by
the post-ministep hook set up in solver_configuration), so that the experiment ends within the termination region, see
experiment_has_ended. The time step is cut at once: unlike the other steps, the last step cannot switch, so further
Newton iterations, as check_constraints asks for the other steps, would not help.
"""
function last_step_is_overshot(protocol::ControlProtocol, controller, state)
    return is_last_control_step(protocol, controller) &&
        get_constraint_status(controller.step.termination, state).after_termination_region
end
