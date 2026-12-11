const RecordedDatasetKind = NamedTuple{
    (:quantity_kind, :unit_system, :natural_units),
    Tuple{String, IS.AbstractUnitSystem, String},
}

"""
Output entries a case file can carry, with the quantity kind and units of the values
recorded for each: voltages per bus, and branch flows at each end in per unit on the
system base.
"""
const RECORDED_DATASETS = Dict{String, RecordedDatasetKind}(
    "PowerFlowVoltageMagnitude" => (
        quantity_kind = "Voltage", unit_system = IS.CU, natural_units = ""),
    "PowerFlowVoltageAngle" => (
        quantity_kind = "Angle", unit_system = IS.NU, natural_units = "rad"),
    "PowerFlowBranchActivePowerFromTo" => (
        quantity_kind = "ActivePower", unit_system = IS.SU, natural_units = ""),
    "PowerFlowBranchActivePowerToFrom" => (
        quantity_kind = "ActivePower", unit_system = IS.SU, natural_units = ""),
    "PowerFlowBranchReactivePowerFromTo" => (
        quantity_kind = "ReactivePower", unit_system = IS.SU, natural_units = ""),
    "PowerFlowBranchReactivePowerToFrom" => (
        quantity_kind = "ReactivePower", unit_system = IS.SU, natural_units = ""),
)

const BRANCH_FLOW_ENTRIES = (
    ("pf", "PowerFlowBranchActivePowerFromTo"),
    ("pt", "PowerFlowBranchActivePowerToFrom"),
    ("qf", "PowerFlowBranchReactivePowerFromTo"),
    ("qt", "PowerFlowBranchReactivePowerToFrom"),
)

"""
The values of one output entry for one component type, in the order the builders
recorded them, with the document id and name of each component.
"""
struct RecordedDataset
    ids::Vector{Int}
    names::Vector{String}
    values::Vector{Float64}
end

"""
The solved operating point a case file carries, recorded by the builders while they
build the input document. Keyed by `(entry_type, component_type)`.
"""
struct RecordedOutputs
    source_type::String
    datasets::Dict{Tuple{String, String}, RecordedDataset}
end

function RecordedOutputs(source_type::AbstractString)
    return RecordedOutputs(
        String(source_type),
        Dict{Tuple{String, String}, RecordedDataset}(),
    )
end

get_source_type(rec::RecordedOutputs) = rec.source_type
get_datasets(rec::RecordedOutputs) = rec.datasets

"""
Record `value` of `entry_type` for the component `id` named `name`. Throws an
`ArgumentError` when `entry_type` is not in [`RECORDED_DATASETS`](@ref).
"""
function record_output!(
    rec::RecordedOutputs,
    entry_type::AbstractString,
    component_type::AbstractString,
    id::Int,
    name::AbstractString,
    value::Real,
)
    if !haskey(RECORDED_DATASETS, entry_type)
        throw(
            ArgumentError(
                "\"$entry_type\" is not a recorded output entry; expected one of " *
                join(sort!(collect(keys(RECORDED_DATASETS))), ", "),
            ),
        )
    end
    dataset = get!(get_datasets(rec), (String(entry_type), String(component_type))) do
        RecordedDataset(Int[], String[], Float64[])
    end
    push!(dataset.ids, id)
    push!(dataset.names, String(name))
    push!(dataset.values, Float64(value))
    return
end

"""
Record the flows at both ends of a branch, from the pm dict keys `pf`, `pt`, `qf` and
`qt` (per unit on the system base). A Matpower file carries them only when its branch
rows have the solved columns 14–17.
"""
function _record_branch_flows!(
    rec::RecordedOutputs,
    component_type::AbstractString,
    id::Int,
    name::AbstractString,
    d::Dict,
)
    for (key, entry_type) in BRANCH_FLOW_ENTRIES
        if haskey(d, key)
            record_output!(rec, entry_type, component_type, id, name, d[key])
        end
    end
    return
end
