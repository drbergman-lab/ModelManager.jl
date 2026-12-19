export CalibrationParameter

################## Source types ##################

"""
    AbstractCalibrationSource

Supertype of the records tracking which variation a [`CalibrationParameter`](@ref) came from.

A source exists so a particle can be reported in the user's own terms — display names, priors,
target values — rather than as the bare CDF coordinates the sampler works in.

Sources are serialised into `problem.jld2` so a run can resume. A source whose maps are derived
from data it already carries round-trips as itself; one holding user-supplied functions may not,
and overrides `_toManifestSource` to strip what JLD2 cannot store.
"""
abstract type AbstractCalibrationSource end

"""
    DVSource <: AbstractCalibrationSource

Tracks that a [`CalibrationParameter`](@ref) originated from a [`DistributedVariation`](@ref).
Stored for display-format CSV reconstruction and JLD2 persistence.
"""
struct DVSource <: AbstractCalibrationSource
    dv::DistributedVariation
end

"""
    CVSource <: AbstractCalibrationSource

Tracks that a [`CalibrationParameter`](@ref) originated from a
[`CoVariation{DistributedVariation}`](@ref).
Stored for display-format CSV reconstruction and JLD2 persistence.
"""
struct CVSource <: AbstractCalibrationSource
    cv::CoVariation{DistributedVariation}
end

"""
    LVSource <: AbstractCalibrationSource

Tracks that a [`CalibrationParameter`](@ref) originated from a user-supplied
[`LatentVariation{<:Distribution}`](@ref).
Stored for display-format CSV reconstruction and JLD2 persistence.
"""
struct LVSource <: AbstractCalibrationSource
    lv::LatentVariation{<:Distribution}
end

"""
    DiscreteSource <: AbstractCalibrationSource

Tracks that a [`CalibrationParameter`](@ref) originated from a [`DiscreteVariation`](@ref).
Stored for display-format CSV reconstruction and JLD2 persistence.
"""
struct DiscreteSource <: AbstractCalibrationSource
    dv::DiscreteVariation
end

"""
    DiscreteCoSource <: AbstractCalibrationSource

Tracks that a [`CalibrationParameter`](@ref) originated from a
[`CoVariation`](@ref) of [`DiscreteVariation`](@ref)s.
Stored for display-format CSV reconstruction and JLD2 persistence.
"""
struct DiscreteCoSource <: AbstractCalibrationSource
    cv::CoVariation{<:DiscreteVariation}
end

#! `DiscreteSource`/`DiscreteCoSource` are new types rather than a widening of `DVSource`/`CVSource`
#! to accept any `ElementaryVariation`. The sources are JLD2-serialised inside `_ProblemManifest`,
#! which stores the concrete type, so re-parameterising an existing one would stop older
#! `problem.jld2` files from loading as themselves and break resume. Adding types is compatible;
#! changing them is not. Gaining a supertype is also compatible — verified against a `problem.jld2`
#! written before these structs subtyped anything.
#!
#! The `CoVariation` inside a `DiscreteCoSource` is parameterised by its members' concrete type
#! (`CoVariation{DiscreteVariation{Float64}}`) since JLD2 on Julia 1.14 could not read back the bare
#! `UnionAll` `CoVariation{DiscreteVariation}` that was stored before. The field stays
#! `CoVariation{<:DiscreteVariation}`, so files holding that older type still match it and load on
#! the Julia versions that could read them.

################## CalibrationParameter ##################

"""
    CalibrationParameter

Internal type pairing an `AbstractCalibrationSource` (the original user-supplied variation)
with the derived `LatentVariation{<:Distribution}` used by the ABC-SMC algorithm.

`CalibrationParameter` objects are stored in a [`CalibrationProblem`](@ref) and are
passed through the calibration loop. The `source` is used only for:
- Writing human-readable display CSVs with interpretable target parameter values.
- Serializing to `problem.jld2` via JLD2 for [`resumeABC`](@ref) without re-supplying
  the original problem.

Users never construct `CalibrationParameter` directly — it is created automatically when
building a [`CalibrationProblem`](@ref) from `DistributedVariation`,
`CoVariation{DistributedVariation}`, or `LatentVariation{<:Distribution}` arguments.

# Fields
- `source::Union{DVSource,CVSource,LVSource}`: The original variation type for provenance.
- `lv::LatentVariation{<:Distribution}`: The derived latent variation used internally
  by the ABC-SMC loop.
"""
struct CalibrationParameter
    source::AbstractCalibrationSource
    lv::LatentVariation{<:Distribution}
end

################## Conversion ##################

"""
    _toCalibrationParameter(av::AbstractVariation) → CalibrationParameter

Convert a user-supplied variation to a [`CalibrationParameter`](@ref).

Accepted inputs:
- [`DistributedVariation`](@ref) → `DVSource`-wrapped parameter
- [`CoVariation{DistributedVariation}`](@ref) → `CVSource`-wrapped parameter
- [`LatentVariation{<:Distribution}`](@ref) → `LVSource`-wrapped parameter

Rejected inputs throw `ArgumentError`.
"""
function _toCalibrationParameter(dv::DistributedVariation)
    return CalibrationParameter(DVSource(dv), LatentVariation(dv))
end

function _toCalibrationParameter(cv::CoVariation{DistributedVariation})
    return CalibrationParameter(CVSource(cv), LatentVariation(cv))
end

function _toCalibrationParameter(lv::LatentVariation{<:Distribution})
    return CalibrationParameter(LVSource(lv), lv)
end

#! Why a reason-returning function rather than throwing directly: `CalibrationProblem` converts its
#! parameters in a comprehension, so a throwing converter reports only the *first* offender. A user
#! with eight variations, two of them unusable, learns about one per run. The throwing methods below
#! are one-liners over this, so a direct `_toCalibrationParameter` call still raises the same message.
"""
    _calibrationRejection(av::AbstractVariation) → Union{Nothing,String}

Return why `av` cannot be a calibration parameter, or `nothing` if it can.
"""
_calibrationRejection(::DistributedVariation) = nothing
_calibrationRejection(::CoVariation{DistributedVariation}) = nothing

#! A latent may share a name with a target only when they are the same number, i.e. when the target's
#! map is the selector of that latent — what Julia's `identity` means for a map handed the whole latent
#! vector. `LatentVariation(dv)` is built that way. Any other map would put two numbers under one name,
#! and `posterior` would silently keep only the target; the user's choice of name is the only thing to
#! change, so it is refused rather than renamed for them. Checked on the map object itself, not by
#! evaluating it.
#! `only` counts too: on one latent it is the same selector as `first`, and on more it throws when the
#! constructor evaluates the maps, so it never gets this far.
_selectsLatent(m, i::Int) = (i == 1 && (m === first || m === only)) ||
                            (m isa Base.Fix2{typeof(getindex)} && m.x == i)

function _calibrationRejection(lv::LatentVariation{<:Distribution})
    clashes = [lv.latent_parameter_names[i]
               for i in eachindex(lv.latent_parameter_names), j in eachindex(lv.target_names)
               if lv.latent_parameter_names[i] == lv.target_names[j] && !_selectsLatent(lv.maps[j], i)]
    isempty(clashes) && return nothing
    return "latent parameter$(length(clashes) == 1 ? "" : "s") $(unique(clashes)) share" *
           "$(length(clashes) == 1 ? "s" : "") a name with a target that is a different number, so " *
           "the posterior could not hold both. Name them apart, or, if the target is meant to be the " *
           "latent itself, make its map the latent's selector (`first` or `only` for a single latent, " *
           "`Base.Fix2(getindex, i)` for latent i). " *
           "For a LatentVariation built from a DiscreteVariation, pass the DiscreteVariation itself."
end

#! Discrete parameters are calibratable. They are represented as `DiscreteUniform` over their value
#! indices, so a particle coordinate stays a CDF value in [0,1] and the quantile does the quantising —
#! the perturbation kernels never see a target value and need no discrete counterpart. What a discrete
#! parameter costs is resolution, not correctness: the sampler explores within-bin variation that has
#! no effect on the simulation. `cdf_grid_k` snapping does not help with that and is deliberately not
#! applied to a discrete coordinate — the dyadic grid is spread evenly over [0,1] rather than over the
#! level bins, so snapping would skew the prior over levels and, at a coarse `k`, leave some
#! unreachable. What does collapse the redundant work is `use_previous=true` in `_createMonadForParams`
#! (an identical parameterization reuses the existing monad) and, across runs, the `SimulationBank`.
#!
#! A single level is the exception, and it is rejected rather than accepted as a degenerate case: the
#! latent `DiscreteUniform(1, 1)` still costs a kernel dimension, one that every proposal draws and no
#! proposal can move, diluting the covariance the kernel fits and adding a coordinate for the bank and
#! the CDF grid to carry. Nothing about the run says so — the posterior column is simply constant — so
#! a value list that lost its other entries used to look like a calibrated parameter.
_singleLevelRejection(n::Int) =
    "$(n == 1 ? "A single value" : "No values") means the parameter can never vary, so ABC-SMC would " *
    "carry a particle coordinate that no proposal can move. Give it at least two levels, or — if the " *
    "value is meant to be fixed — set it in the reference simulation or monad the problem is built " *
    "from and leave it out of `parameters`."

_calibrationRejection(dv::DiscreteVariation) =
    length(dv) < 2 ? _singleLevelRejection(length(dv)) : nothing
_calibrationRejection(cv::CoVariation{<:DiscreteVariation}) =
    length(cv) < 2 ? _singleLevelRejection(length(cv)) : nothing

#! Still rejected: a `LatentVariation` whose latent parameters are a raw value vector rather than a
#! distribution. `variationValues` treats that branch's latent values as *indices* in the CDF path,
#! which is a different convention from the one ABC-SMC needs. Build it from a `DiscreteVariation`
#! instead and the conversion happens for you.
_calibrationRejection(::LatentVariation) =
    "A LatentVariation for calibration must have Distribution latent parameters. Pass the " *
    "DiscreteVariation itself — it is converted to a DiscreteUniform over its value indices — or " *
    "construct the LatentVariation with Distribution latent parameters."

_calibrationRejection(av::AbstractVariation) =
    "Unsupported variation type for calibration: $(typeof(av))."

#! `Any`, not `AbstractVariation`: `parameters` is an `AbstractVector` and nothing narrows it before
#! this, so a stray number or `nothing` in the list reached `_calibrationRejection` and raised a
#! `MethodError` on an internal — the one input that escaped the aggregated report built for exactly
#! this kind of mistake.
_calibrationRejection(av) =
    "Not a variation: $(typeof(av)). Calibration parameters are DistributedVariation, " *
    "CoVariation, DiscreteVariation, or LatentVariation with Distribution latent parameters."

function _toCalibrationParameter(dv::DiscreteVariation)
    reason = _calibrationRejection(dv)
    isnothing(reason) || throw(ArgumentError(reason))
    return CalibrationParameter(DiscreteSource(dv), LatentVariation(dv))
end

function _toCalibrationParameter(cv::CoVariation{<:DiscreteVariation})
    reason = _calibrationRejection(cv)
    isnothing(reason) || throw(ArgumentError(reason))
    return CalibrationParameter(DiscreteCoSource(cv), LatentVariation(cv))
end
_toCalibrationParameter(av::LatentVariation) = throw(ArgumentError(_calibrationRejection(av)))
_toCalibrationParameter(av::AbstractVariation) = throw(ArgumentError(_calibrationRejection(av)))

#! `variationName` covers ElementaryVariation, CoVariation and LatentVariation; anything else is by
#! definition an unsupported type, and naming it by type is the more useful message there anyway.
_variationLabel(av) = applicable(variationName, av) ? variationName(av) : string(typeof(av))

"""
    _toCalibrationParameters(parameters::AbstractVector) → Vector{CalibrationParameter}

Convert every element, reporting **all** unusable parameters in one error rather than the first.
"""
function _toCalibrationParameters(parameters::AbstractVector)
    rejected = Tuple{Int,String,String}[]
    for (i, av) in enumerate(parameters)
        reason = _calibrationRejection(av)
        isnothing(reason) || push!(rejected, (i, _variationLabel(av), reason))
    end
    if !isempty(rejected)
        lines = ["  [$(i)] $(name): $(reason)" for (i, name, reason) in rejected]
        #! No blanket explanation any more. It used to say ABC-SMC needs a continuous prior for every
        #! parameter, which stopped being true when discrete variations became calibratable — and it
        #! was the last line of the message, so it outranked the per-parameter reasons above it. Each
        #! rejection now says what is wrong with that parameter and what to pass instead.
        throw(ArgumentError("""
        $(length(rejected)) of $(length(parameters)) parameters cannot be used for calibration:
        $(join(lines, "\n"))
        """))
    end
    cps = CalibrationParameter[_toCalibrationParameter(av) for av in parameters]
    _assertUniqueColumns(cps)
    return cps
end

#! Every parameter's columns share two frames — the display frame (`posterior`, `particles.csv`) and
#! the CDF frame (`cdfs.csv`) — and a repeated name in either overwrites one parameter's column with
#! another's, with no error.
function _assertUniqueColumns(cps::Vector{CalibrationParameter})
    for (frame, cols) in (("posterior", vcat(String[], _displayColumns.(cps)...)),
                          ("CDF", vcat(String[], (cp.lv.latent_parameter_names for cp in cps)...)))
        dup = unique(c for c in cols if count(==(c), cols) > 1)
        isempty(dup) || throw(ArgumentError(
            "Calibration parameters share the $(frame) column name$(length(dup) == 1 ? "" : "s") " *
            "$(dup), so one would overwrite the other. Give the variations distinct names with `name=`."))
    end
end

################## Display column helpers ##################

"""
    _displayColumns(cp::CalibrationParameter) → Vector{String}

Return the column names used in human-readable generation CSVs for this parameter.

- `DVSource`: one column — `variationName(dv)`, i.e. the user-supplied name (or its
  `shortVariationName` default). This is the friendly name, not the raw DB column.
- `CVSource`: one column per covaried target — `variationName(v)` for each individual
  `DistributedVariation` in the `CoVariation`.
- `LVSource`: latent parameter names (user-supplied, actual sampled values not CDFs)
  followed by `lv.target_names`, less any target named like a latent: such a target's map is the
  latent's selector, so the latent's column already holds it.

The mapping from display names back to DB column names is written to `parameters.toml`
by `_writeParametersTOML`.
"""
_displayColumns(cp::CalibrationParameter) = _displayColumns(cp.source, cp.lv)

#! Every source's display columns are its target columns, except `LVSource`, which prepends the latent
#! samples. Defining the display columns *through* `_targetColumns` is what lets a reader that needs
#! only the targets -- `createTrial` from a draw frame -- ask for them by name instead of assuming they
#! are the trailing columns.
_displayColumns(s::AbstractCalibrationSource, lv::LatentVariation) = _targetColumns(s, lv)

#! A target named like a latent is dropped, because `CalibrationProblem` admits that only when its map
#! is the latent's selector, so the latent's column already holds it (`LatentVariation(dv)`, map
#! `first`). Only that pair is merged: two *targets* sharing a name stay two entries, so
#! `_assertUniqueColumns` sees the clash instead of one value silently replacing the other.
#! `_particleRowToDisplay` drops the same positions, so the two stay aligned.
_displayColumns(::LVSource, lv::LatentVariation) =
    [lv.latent_parameter_names..., _targetsApartFromLatents(lv)...]

_targetsApartFromLatents(lv::LatentVariation) =
    [t for t in _targetColumns(LVSource, lv) if t ∉ lv.latent_parameter_names]

"""
    _targetColumns(cp::CalibrationParameter) → Vector{String}

The display columns holding a parameter's target values, in `cp.lv.targets` order. A subset of
`_displayColumns(cp)`: the whole of it for every source but `LVSource`, whose latent samples are
displayed too.
"""
_targetColumns(cp::CalibrationParameter) = _targetColumns(cp.source, cp.lv)

_targetColumns(s::DVSource, ::LatentVariation) =
    [variationName(s.dv)]

_targetColumns(s::CVSource, ::LatentVariation) =
    [variationName(v) for v in s.cv.variations]

_targetColumns(s::DiscreteSource, ::LatentVariation) =
    [variationName(s.dv)]

_targetColumns(s::DiscreteCoSource, ::LatentVariation) =
    [variationName(v) for v in s.cv.variations]

_targetColumns(::LVSource, lv::LatentVariation) = lv.target_names
#! `LVSource` has no field the display method needs, so it may pass the type.
_targetColumns(::Type{LVSource}, lv::LatentVariation) = lv.target_names

################## Distribution string representation ##################

"""
    _distString(d::Distribution) → String

Return a concise human-readable string representation of a distribution for use in
`parameters.toml`. Uses the type name and named field values (e.g.
`"Uniform(a=0.0, b=1.0)"`, `"Normal(μ=0.0, σ=1.0)"`). Not intended for eval/roundtrip.
"""
function _distString(d::Distribution)
    T = typeof(d)
    type_name = string(Base.nameof(T))
    fns = fieldnames(T)
    isempty(fns) && return type_name * "()"
    params = join(["$(fn)=$(getfield(d, fn))" for fn in fns], ", ")
    return "$(type_name)($(params))"
end

################## _StrippedLVSource — serializable substitute for LVSource ##################

"""
    _StrippedLVSource

Serializable substitute for `LVSource` used when the associated
[`LatentVariation`](@ref) contains anonymous-function maps that JLD2 cannot serialize.
Stores all data fields of the `LatentVariation` (distributions, names, targets, types)
but omits `maps` and `inverse_maps`. Saved by `_saveProblem` when anonymous functions
are detected; at resume time the user must re-supply the full `CalibrationProblem` and
the maps are validated against stored particle data.
"""
struct _StrippedLVSource
    latent_parameters::Vector  # elements: <:Distribution
    latent_parameter_names::Vector{String}
    locations::Vector{Symbol}
    targets::Vector{XMLPath}
    target_names::Vector{String}
    types::Vector{DataType}
    name::String
end

function _StrippedLVSource(lv::LatentVariation{<:Distribution})
    return _StrippedLVSource(lv.latent_parameters, lv.latent_parameter_names,
                             lv.locations, lv.targets, lv.target_names, lv.types, lv.name)
end
_StrippedLVSource(src::LVSource) = _StrippedLVSource(src.lv)

#! This is JLD2's own test -- `T <: Function && isgensym(Symbol(T))` at
#! JLD2/src/data/writing_datatypes.jl:446, where it warns that it "only stores functions by name" --
#! spelled out rather than called, because `JLD2.isgensym` is internal and a one-line predicate is not
#! worth coupling to a private name; a change there then shows up as a behaviour difference, not a
#! load error. It asks about the *type*: a top-level function's singleton type prints as
#! `typeof(sq)`, a closure's as `var"#f#make##0"{Int64}` and a lambda's as `var"#12#13"`, both
#! carrying a `#`, while a callable struct's type is its own ordinary name. The earlier
#! `nameof`-prefix test asked about the function instead, and `nameof` of a closure defined as
#! `f(s) = k` inside `make(k)` is just `:f`.
"""
    _isAnonymousFunction(f::Function) → Bool

Whether `f` cannot be restored by name in a fresh Julia session -- which is what JLD2 needs to bring
a saved `CalibrationProblem` back, and the same test JLD2 itself applies before warning that it only
stores functions by name. `false` for a function defined at the top level of a module and for a
callable struct (JLD2 stores those as a type plus fields); `true` for a lambda *and* for a named
function defined inside another function, a `let` or a `@testset`, because those are closure types
whose names exist only in the session that compiled them.
"""
_isAnonymousFunction(f::Function) = occursin('#', string(typeof(f)))

#! A `QoI` is only as restorable as the two functions inside it, so it is anonymous if either is. Both
#! are checked: a named `compute` with an anonymous `reduce` would round-trip as a QoI that silently
#! averages instead of doing the monad-level step it was written for.
#!
#! `q.data` is deliberately NOT consulted. It is data, not code, and JLD2 stores it inside the `QoI`
#! like any other field, so a `QoI` carrying an observation resumes with that observation — which is
#! the whole point of the slot, and why `_ProblemManifest` needed no field for it.
_isAnonymousFunction(q::QoI) = _isAnonymousFunction(q.compute) || _isAnonymousFunction(q.reduce)
_isAnonymousFunction(qs::AbstractVector{QoI}) = any(_isAnonymousFunction, qs)

################## Row conversion: CDF coords → display values ##################

"""
    _particleRowToDisplay(cp::CalibrationParameter, cdf_vals::Vector{Float64}) → Vector{Float64}

Convert a row of CDF coordinates to human-readable display values.

- `DVSource` / `CVSource`: returns the actual target parameter value(s). The internal
  `LatentVariation` applies `quantile(prior, cdf)` (and the user's map) to obtain
  interpretable values.
- `LVSource`: returns the latent parameter values at the coordinates (honouring `lv.flips`),
  followed by the target values, less any target named like a latent (see `_displayColumns`).

The returned vector corresponds element-wise to `_displayColumns`.
"""
_particleRowToDisplay(cp::CalibrationParameter, cdf_vals::Vector{Float64}) =
    _particleRowToDisplay(cp.source, cp.lv, cdf_vals)

function _particleRowToDisplay(::DVSource, lv::LatentVariation, cdf_vals::Vector{Float64})
    return variationValues(lv, cdf_vals)
end

function _particleRowToDisplay(::CVSource, lv::LatentVariation, cdf_vals::Vector{Float64})
    return variationValues(lv, cdf_vals)
end

#! The value, not the index: `variationValues` maps the CDF through the latent `DiscreteUniform` and
#! the forward map, so the display CSV carries what the model was actually run with.
function _particleRowToDisplay(::DiscreteSource, lv::LatentVariation, cdf_vals::Vector{Float64})
    return variationValues(lv, cdf_vals)
end

function _particleRowToDisplay(::DiscreteCoSource, lv::LatentVariation, cdf_vals::Vector{Float64})
    return variationValues(lv, cdf_vals)
end

function _particleRowToDisplay(::LVSource, lv::LatentVariation, cdf_vals::Vector{Float64})
    lp_vals     = _latentValues(lv, cdf_vals)
    target_vals = variationValues(lv, cdf_vals)
    keep        = [t ∉ lv.latent_parameter_names for t in _targetColumns(LVSource, lv)]
    return [lp_vals..., target_vals[keep]...]
end
