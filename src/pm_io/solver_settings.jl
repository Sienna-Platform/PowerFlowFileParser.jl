const _SYSTEM_WIDE_DTYPES = Dict(_system_wide_dtypes_v35)

function _setting_value(
    ::Type{String},
    value::AbstractString,
    ::AbstractString,
    ::AbstractString,
)
    return String(_strip_quote_pair(value))
end

function _setting_value(
    ::Type{T},
    value::AbstractString,
    record::AbstractString,
    field::AbstractString,
) where {T <: Number}
    parsed = tryparse(T, value)
    if isnothing(parsed)
        throw(
            IS.DataFormatError(
                "SYSTEM-WIDE DATA record $record, field $field: value '$value' is not a $T",
            ),
        )
    end
    return parsed
end

# RATING records are labels, not settings.
function _parse_system_wide_record!(settings::Dict{String, Any}, line::AbstractString)
    # The record splitter also splits on spaces, so remove the spaces around `=`.
    elements, _ = _get_line_elements(replace(line, r"\s*=\s*" => "="))
    record = uppercase(elements[1])
    record == "RATING" && return
    if !haskey(_system_wide_data_sections_v35, record)
        @debug "Ignoring unknown SYSTEM-WIDE DATA record $record" _group =
            IS.LOG_GROUP_PARSING
        return
    end
    known = _system_wide_data_sections_v35[record]
    values = Dict{String, Any}()
    for (i, element) in enumerate(elements[2:end])
        parts = split(element, '='; limit = 2)
        if length(parts) == 2
            field, value = uppercase(parts[1]), parts[2]
        elseif i == 1 && record == "SOLVER" && !isempty(element)
            field, value = "METHOD", element
        else
            isempty(element) ||
                @debug "Ignoring '$element' in record $record" _group = IS.LOG_GROUP_PARSING
            continue
        end
        # An empty value is a field that the file does not give.
        isempty(value) && continue
        if field in known
            values[field] =
                _setting_value(_SYSTEM_WIDE_DTYPES[field], value, record, field)
        else
            @debug "Ignoring unknown field $field in record $record" _group =
                IS.LOG_GROUP_PARSING
        end
    end
    isempty(values) || merge!(get!(() -> Dict{String, Any}(), settings, record), values)
    return
end

"""
Records of the SYSTEM-WIDE DATA block, which starts after the two title lines. The block
ends at the first record that starts with an integer: the `0` terminator, or bus data when
the file has no block.
"""
function _parse_system_wide_data(data_lines::Vector{String}, header_line::Int)
    settings = Dict{String, Any}()
    for line in data_lines[(header_line + 3):end]
        line = strip(line)
        (isempty(line) || startswith(line, "@!")) && continue
        token = strip(first(split(line, [',', '/']; limit = 2)))
        isnothing(tryparse(Int, token)) || break
        _parse_system_wide_record!(settings, line)
    end
    return settings
end

"""
    has_solver_settings(pm_data)

Return `true` if `pm_data` has solver settings. Only a PSS/E v34 or v35 file with a
SYSTEM-WIDE DATA block has them.
"""
function has_solver_settings(pm_data::PowerModelsData)::Bool
    return haskey(pm_data.data, "solver_settings")
end

"""
    write_solver_settings(filename, pm_data; force = false)

Write the solver settings of `pm_data` to the JSON file `filename` and return `filename`.

The file has `source_type`, `source_version`, `base_power` and `records`. `records` holds
the GENERAL, GAUSS, NEWTON, ADJUST, TYSL and SOLVER records with the values and units of the
source file. A field that the source file does not give is not written.

Throw an `ArgumentError` if `pm_data` has no solver settings, or if `filename` exists and
`force` is `false`.
"""
function write_solver_settings(
    filename::AbstractString,
    pm_data::PowerModelsData;
    force::Bool = false,
)
    if !has_solver_settings(pm_data)
        throw(
            ArgumentError(
                "The case has no solver settings: only a PSS/E v34 or v35 file with a " *
                "SYSTEM-WIDE DATA block has them",
            ),
        )
    end
    if isfile(filename) && !force
        throw(ArgumentError("$filename already exists; pass force = true to overwrite"))
    end
    data = pm_data.data
    JSON.json(
        filename,
        Dict(
            "source_type" => data["source_type"],
            "source_version" => parse(Int, data["source_version"]),
            "base_power" => data["baseMVA"],
            "records" => data["solver_settings"],
        );
        pretty = true,
    )
    return filename
end
