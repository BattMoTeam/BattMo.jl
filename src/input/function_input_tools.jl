export polyfit, update_json_input, compute_ocp_from_string

function polyfit(
        x,
        y;
        degree = 5,
    )

    """Compute the OCP fitted function for a material based on the given data"""

    # Check if x, and y are valid
    if ndims(x) > 1
        error("ValueError: x should be one-dimensional")
    elseif ndims(y) > 1
        error("ValueError: y should be one-dimensional")
    elseif size(x) != size(y)
        error("ValueError: size(y) should be equal to size(y)")

    end

    fit_ = fit(x, y, degree)


    return fit_
end

function update_json_input(;
        file_path::String = nothing,
        interpolation_object = nothing,
        component_name::String = nothing,
        x_name::String = nothing,
        y_name::String = nothing,
        new_file_path = nothing,
    )

    """Update json input file with a new function expression for the following quantities:
    	- openCircuitPotential
    	- Electrolyte conductivity
    	- Electrolyte diffusion coefficient
    """

    if isa(interpolation_object, String)

        expression = interpolation_object
    else
        coeffs = coeffs(interpolation_object)
        expression = ""
        for i in collect(1:(size(coeffs)[1] - 1))

            coeff = coeffs[i]
            j = i - 1
            if i == 1

                expression *= "$coeff "
            else
                expression *= "+ $coeff * $x_name^$j "
            end
        end
    end

    json_data = Dict{String, Any}()

    open(file_path, "r") do io
        json_data = JSON.parse(io; dicttype = Dict{String, Any})
    end


    if y_name == "openCircuitPotential"
        if !(x_name in ["SOC", "c", "T", "cmax"])
            error("ValueError: The x_name: '$x_name'is not recognized by the 'update_json_input' function. Please enter 'SOC', 'c', 'T' or 'cmax'.")
        end
        if haskey(json_data, component_name)
            if haskey(json_data[component_name], "Coating")
                if haskey(json_data[component_name]["Coating"], "ActiveMaterial")
                    if haskey(json_data[component_name]["Coating"]["ActiveMaterial"], "Interface")
                        if haskey(json_data[component_name]["Coating"]["ActiveMaterial"]["Interface"], "openCircuitPotential")
                            if haskey(json_data[component_name]["Coating"]["ActiveMaterial"]["Interface"]["openCircuitPotential"], "function")
                                json_data[component_name]["Coating"]["ActiveMaterial"]["Interface"]["openCircuitPotential"]["function"] = expression
                                json_data[component_name]["Coating"]["ActiveMaterial"]["Interface"]["openCircuitPotential"]["argumentlist"] = [x_name]
                            elseif haskey(json_data[component_name]["Coating"]["ActiveMaterial"]["Interface"]["openCircuitPotential"], "functionname")
                                delete!(json_data[component_name]["Coating"]["ActiveMaterial"]["Interface"]["openCircuitPotential"], "functionname")
                                json_data[component_name]["Coating"]["ActiveMaterial"]["Interface"]["openCircuitPotential"]["function"] = expression
                                json_data[component_name]["Coating"]["ActiveMaterial"]["Interface"]["openCircuitPotential"]["argumentlist"] = [x_name]
                            else
                                json_data[component_name]["Coating"]["ActiveMaterial"]["Interface"]["openCircuitPotential"]["function"] = expression
                                json_data[component_name]["Coating"]["ActiveMaterial"]["Interface"]["openCircuitPotential"]["argumentlist"] = [x_name]
                            end
                        else
                            json_data[component_name]["Coating"]["ActiveMaterial"]["Interface"]["openCircuitPotential"]["type"] = "function"
                            json_data[component_name]["Coating"]["ActiveMaterial"]["Interface"]["openCircuitPotential"]["function"] = expression
                            json_data[component_name]["Coating"]["ActiveMaterial"]["Interface"]["openCircuitPotential"]["argumentlist"] = [x_name]

                        end
                    else
                        json_data[component_name]["Coating"]["ActiveMaterial"]["Interface"]["openCircuitPotential"]["type"] = "function"
                        json_data[component_name]["Coating"]["ActiveMaterial"]["Interface"]["openCircuitPotential"]["function"] = expression
                        json_data[component_name]["Coating"]["ActiveMaterial"]["Interface"]["openCircuitPotential"]["argumentlist"] = [x_name]
                    end
                else
                    json_data[component_name]["Coating"]["ActiveMaterial"]["Interface"]["openCircuitPotential"]["type"] = "function"
                    json_data[component_name]["Coating"]["ActiveMaterial"]["Interface"]["openCircuitPotential"]["function"] = expression
                    json_data[component_name]["Coating"]["ActiveMaterial"]["Interface"]["openCircuitPotential"]["argumentlist"] = [x_name]

                end
            else
                json_data[component_name]["Coating"]["ActiveMaterial"]["Interface"]["openCircuitPotential"]["type"] = "function"
                json_data[component_name]["Coating"]["ActiveMaterial"]["Interface"]["openCircuitPotential"]["function"] = expression
                json_data[component_name]["Coating"]["ActiveMaterial"]["Interface"]["openCircuitPotential"]["argumentlist"] = [x_name]

            end
        else
            json_data[component_name]["Coating"]["ActiveMaterial"]["Interface"]["openCircuitPotential"]["type"] = "function"
            json_data[component_name]["Coating"]["ActiveMaterial"]["Interface"]["openCircuitPotential"]["function"] = expression
            json_data[component_name]["Coating"]["ActiveMaterial"]["Interface"]["openCircuitPotential"]["argumentlist"] = [x_name]
        end
    elseif y_name == "ionicConductivity" || y_name == "diffusionCoefficient"
        if !(x_name in ["c", "T"])
            error("ValueError: The x_name: '$x_name'is not recognized by the 'update_json_input' function. Please enter 'c' or 'T'.")
        end
        if haskey(json_data, "Electrolyte")
            if haskey(json_data["Electrolyte"], y_name)
                if haskey(json_data["Electrolyte"][y_name], "function")
                    json_data["Electrolyte"][y_name]["function"] = expression
                    json_data["Electrolyte"][y_name]["argumentlist"] = [x_name]
                elseif haskey(json_data["Electrolyte"][y_name], "functionname")
                    delete!(json_data["Electrolyte"][y_name], "functionname")
                    json_data["Electrolyte"][y_name]["function"] = expression
                    json_data["Electrolyte"][y_name]["argumentlist"] = [x_name]
                else
                    json_data["Electrolyte"][y_name]["function"] = expression
                    json_data["Electrolyte"][y_name]["argumentlist"] = [x_name]
                end
            else
                json_data["Electrolyte"][y_name]["type"] = "function"
                json_data["Electrolyte"][y_name]["function"] = expression
                json_data["Electrolyte"][y_name]["argumentlist"] = [x_name]
            end
        else
            json_data["Electrolyte"][y_name]["type"] = "function"
            json_data["Electrolyte"][y_name]["function"] = expression
            json_data["Electrolyte"][y_name]["argumentlist"] = [x_name]
        end

    else
        error("ValueError: The y_name: '$y_name'is not recognized by the 'update_json_input' function. Please enter 'openCircuitPotential', 'ionicConductivity' or 'diffusionCoefficient'.")
    end
    if new_file_path !== nothing
        open(new_file_path, "w") do io
            JSON.json(io, json_data; pretty = 4)
        end
    else

        open(file_path, "w") do io
            JSON.json(io, json_data; pretty = 4)
        end
    end

    return expression

end

"""
Parameter functions of a cell (open-circuit potential, diffusion coefficients, reaction rate constant,
conductivity, entropy change). Each role has one calling convention, used for every kind of input:
`(c, T, refT, cmax)` for the open-circuit potential, the diffusion coefficient and the reaction rate
constant of an active material, `(c, cmax)` for the entropy change, and `(c, T)` for the electrolyte.
The kind of a parameter (a constant, a table, an expression or a Julia function) is part of its type, so
that the secondary variables call it directly, also inside a GPU kernel.
"""
abstract type AbstractParameterFunction end

"""
    ConstantFunction(value)

Parameter with a constant value, whatever the arguments.
"""
struct ConstantFunction{T} <: AbstractParameterFunction
    value::T
end

(f::ConstantFunction)(args::Vararg{Any, N}) where {N} = f.value

"""
    StoichiometryTable(interpolant)

Active material parameter tabulated against the stoichiometry `c / cmax`.
"""
struct StoichiometryTable{I} <: AbstractParameterFunction
    interpolant::I
end

(f::StoichiometryTable)(c, T, refT, cmax) = f.interpolant(c / cmax)
(f::StoichiometryTable)(c, cmax) = f.interpolant(c / cmax)

"""
    ConcentrationTable(interpolant)

Parameter tabulated against the concentration `c`.
"""
struct ConcentrationTable{I} <: AbstractParameterFunction
    interpolant::I
end

(f::ConcentrationTable)(c, T) = f.interpolant(c)
(f::ConcentrationTable)(c, T, refT, cmax) = f.interpolant(c)

"""
    ExpressionFunction(func)

Parameter given as an expression of its arguments in the input, compiled to a `RuntimeGeneratedFunction`.
"""
struct ExpressionFunction{F} <: AbstractParameterFunction
    func::F
end

(f::ExpressionFunction)(args::Vararg{Any, N}) where {N} = f.func(args...)

# The expression body is not needed to call the function, and is not a valid kernel argument.
Adapt.adapt_structure(to, f::ExpressionFunction) = ExpressionFunction(RuntimeGeneratedFunctions.drop_expr(f.func))
Adapt.@adapt_structure ConstantFunction
Adapt.@adapt_structure StoichiometryTable
Adapt.@adapt_structure ConcentrationTable

"""
    setup_function(base_path, parameter_value, component, parameter_name)

The parameter function given by `parameter_value` in the input: a number (`ConstantFunction`), an expression
(`ExpressionFunction`), a table with keys "x" and "y" (`ConcentrationTable` for the electrolyte,
`StoichiometryTable` for an active material), or a function name with an optional file that defines it.
"""
function setup_function(base_path, parameter_value, component, parameter_name)

    if isa(parameter_value, Real)

        return ConstantFunction(parameter_value)

    elseif isa(parameter_value, String)

        exp = setup_evaluation_expression_from_string(parameter_value, component, parameter_name)
        return ExpressionFunction(@RuntimeGeneratedFunction(exp))

    elseif isa(parameter_value, Dict)

        if haskey(parameter_value, "FunctionName")
            # This is a function defined by the user, so we check if it has a FunctionName key and set it up accordingly
            function_name = parameter_value["FunctionName"]

            if haskey(parameter_value, "FilePath")
                raw_path = parameter_value["FilePath"]
                function_path = joinpath(base_path, normalize_path(raw_path))
            else
                function_path = nothing
            end

            return setup_function_from_function_name(function_name; file_path = function_path)

        elseif haskey(parameter_value, "x") && haskey(parameter_value, "y")

            # JSON arrays parse as Vector{Any}, which a device kernel cannot take; float. gives a concrete element type.
            interpolant = get_1d_interpolator(float.(parameter_value["x"]), float.(parameter_value["y"]), cap_endpoints = false)
            return component == "Electrolyte" ? ConcentrationTable(interpolant) : StoichiometryTable(interpolant)

        else
            error("Dictionary input for parameter function must have either a 'FunctionName' key or 'x' and 'y' keys for tabulated data.")
        end
    else
        error("Unsupported type for parameter function. Must be either a Real, String, or Dict.")
    end

end

"""
    setup_function_from_function_name(function_name; file_path = nothing)

The function or callable named `function_name`, defined in BattMo or in `Main`, or else loaded into `Main`
from `file_path`. It is returned as it is, to be called directly. A function loaded from a file is newer
than the calls that are running: `Simulation` and `solve` continue in the latest world (`invokelatest`)
after setting up the functions.
"""
function setup_function_from_function_name(function_name::String; file_path::Union{String, Nothing} = nothing)
    symb = Symbol(function_name)

    if isdefined(BattMo, symb)
        func = getfield(BattMo, symb)
        return make_invokable(func)
    elseif isdefined(Main, symb)
        func = Base.invokelatest(() -> getfield(Main, symb))
        return make_invokable(func)
    elseif !isnothing(file_path)
        if isfile(file_path)
            Base.include(Main, file_path)
            if Base.invokelatest(isdefined, Main, symb)
                func = Base.invokelatest(() -> getfield(Main, symb))
                return make_invokable(func)
            else
                error("Function '$function_name' not defined in file '$file_path'.")
            end
        else
            error("Function '$function_name' not found and file '$file_path' does not exist.")
        end
    else
        error("Function $function_name is not found within BattMo and no path file is provided.")
    end
end

# --- Helper functions ---

"""
    make_invokable(func)

The callable used for a function given by name: Julia functions and BattMo's parameter functions as they
are. Extensions add methods for other callables (Python functions with PythonCall).
"""
make_invokable(func::Union{Function, AbstractParameterFunction}) = func

function make_invokable(func)
    error("Unsupported callable type $(typeof(func)). Load the relevant extension or pass a Julia function. Only Python functions (via PythonCall) and Julia functions are currently supported.")
end

function setup_evaluation_expression_from_string(str, component, parameter_name)
    """ setup the Expr from a sting for the OCP function, with the proper signature."""

    if parameter_name == "OpenCircuitPotential"
        return setup_ocp_evaluation_expression_from_string(str)
    elseif parameter_name == "DiffusionCoefficient"
        if component == "Electrolyte"
            return setup_diffusivity_evaluation_expression_from_string(str)
        else
            return setup_electrode_diff_evaluation_expression_from_string(str)
        end
    elseif parameter_name == "IonicConductivity"
        return setup_conductivity_evaluation_expression_from_string(str)
    elseif parameter_name == "ReactionRateConstant"
        return setup_reaction_rate_constant_evaluation_expression_from_string(str)
    elseif parameter_name == "EntropyChange"
        return setup_entropy_change_evaluation_expression_from_string(str)
    else
        error(
            "ValueError: The parameter_name: '$parameter_name'is not recognized by the 'setup_evaluation_expression_from_string' function. Please enter 'OpenCircuitPotential', 'DiffusionCoefficient', 'IonicConductivity', 'ReactionRateConstant' or 'EntropyChange'.",
        )
    end

end

function setup_entropy_change_evaluation_expression_from_string(str)
    """ setup the Expr from a sting for the entropy change function, with the proper signature."""

    str = "function f(c, cmax) return $str end"
    return Meta.parse(str)

end


function setup_ocp_evaluation_expression_from_string(str)
    """ setup the Expr from a sting for the OCP function, with the proper signature."""

    str = "function f(c, T, refT, cmax) return $str end"
    return Meta.parse(str)

end

function setup_diffusivity_evaluation_expression_from_string(str)
    """ setup the Expr from a sting for the electrolyte diffusivity function, with the proper signature."""

    str = "function f(c, T) return $str end"
    return Meta.parse(str)

end

function setup_conductivity_evaluation_expression_from_string(str)
    """ setup the Expr from a sting for the electrolyte conductivity function, with the proper signature."""

    str = "function f(c, T) return $str end"
    return Meta.parse(str)

end

function setup_reaction_rate_constant_evaluation_expression_from_string(str)
    """ setup the Expr from a sting for the electrolyte conductivity function, with the proper signature."""

    str = "function f(c, T, refT, cmax) return $str end"
    return Meta.parse(str)

end

function setup_electrode_diff_evaluation_expression_from_string(str)
    """ setup the Expr from a sting for the OCP function, with the proper signature."""

    str = "function f(c, T, refT, cmax) return $str end"
    return Meta.parse(str)

end
