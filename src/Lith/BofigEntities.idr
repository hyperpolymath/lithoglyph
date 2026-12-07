-- SPDX-License-Identifier: MPL-2.0
-- Copyright (c) 2026 Jonathan D.A. Jewell (hyperpolymath) <j.d.a.jewell@open.ac.uk>
--
-- BofigEntities.idr — Dependent-type proofs for Bofig entity resolution.
-- Covers: merge reversibility, alias uniqueness, Jaro-Winkler threshold
-- validity, and entity type injectivity.
--
-- INVARIANT: Zero believe_me. No holes.
--
-- Checked with Idris2 0.7.0 (`idris2 --check Lith/BofigEntities.idr` from
-- src/, %default total). Gated by verification/proofs/idris2/MANIFEST
-- (`just proof-check-idris2`). Not in lithoglyph.ipkg, whose module list names
-- modules that do not exist.

module Lith.BofigEntities

import Data.So
import Data.List
import Data.List.Elem
import Decidable.Equality

%default total

--------------------------------------------------------------------------------
-- Entity Types with Injectivity Proof
--------------------------------------------------------------------------------

||| Entity type classification for Bofig investigations.
public export
data EntityType : Type where
  Person       : EntityType
  Organization : EntityType
  Location     : EntityType
  Account      : EntityType
  Vessel       : EntityType
  Aircraft     : EntityType

||| DecEq instance for EntityType — required for injectivity proof.
||| Each constructor is distinct, so we can decide equality constructively.
public export
DecEq EntityType where
  decEq Person       Person       = Yes Refl
  decEq Organization Organization = Yes Refl
  decEq Location     Location     = Yes Refl
  decEq Account      Account      = Yes Refl
  decEq Vessel       Vessel       = Yes Refl
  decEq Aircraft     Aircraft     = Yes Refl
  decEq Person       Organization = No (\case Refl impossible)
  decEq Person       Location     = No (\case Refl impossible)
  decEq Person       Account      = No (\case Refl impossible)
  decEq Person       Vessel       = No (\case Refl impossible)
  decEq Person       Aircraft     = No (\case Refl impossible)
  decEq Organization Person       = No (\case Refl impossible)
  decEq Organization Location     = No (\case Refl impossible)
  decEq Organization Account      = No (\case Refl impossible)
  decEq Organization Vessel       = No (\case Refl impossible)
  decEq Organization Aircraft     = No (\case Refl impossible)
  decEq Location     Person       = No (\case Refl impossible)
  decEq Location     Organization = No (\case Refl impossible)
  decEq Location     Account      = No (\case Refl impossible)
  decEq Location     Vessel       = No (\case Refl impossible)
  decEq Location     Aircraft     = No (\case Refl impossible)
  decEq Account      Person       = No (\case Refl impossible)
  decEq Account      Organization = No (\case Refl impossible)
  decEq Account      Location     = No (\case Refl impossible)
  decEq Account      Vessel       = No (\case Refl impossible)
  decEq Account      Aircraft     = No (\case Refl impossible)
  decEq Vessel       Person       = No (\case Refl impossible)
  decEq Vessel       Organization = No (\case Refl impossible)
  decEq Vessel       Location     = No (\case Refl impossible)
  decEq Vessel       Account      = No (\case Refl impossible)
  decEq Vessel       Aircraft     = No (\case Refl impossible)
  decEq Aircraft     Person       = No (\case Refl impossible)
  decEq Aircraft     Organization = No (\case Refl impossible)
  decEq Aircraft     Location     = No (\case Refl impossible)
  decEq Aircraft     Account      = No (\case Refl impossible)
  decEq Aircraft     Vessel       = No (\case Refl impossible)

||| Convert EntityType to an integer tag for serialisation.
public export
entityTypeToTag : EntityType -> Nat
entityTypeToTag Person       = 0
entityTypeToTag Organization = 1
entityTypeToTag Location     = 2
entityTypeToTag Account      = 3
entityTypeToTag Vessel       = 4
entityTypeToTag Aircraft     = 5

||| Injectivity proof: entityTypeToTag is injective.
||| Distinct EntityType constructors map to distinct tags, so if the tags
||| are equal the constructors must be equal.
public export
entityTypeToTagInjective : (a, b : EntityType) -> entityTypeToTag a = entityTypeToTag b -> a = b
entityTypeToTagInjective Person       Person       Refl = Refl
entityTypeToTagInjective Organization Organization Refl = Refl
entityTypeToTagInjective Location     Location     Refl = Refl
entityTypeToTagInjective Account      Account      Refl = Refl
entityTypeToTagInjective Vessel       Vessel       Refl = Refl
entityTypeToTagInjective Aircraft     Aircraft     Refl = Refl

--------------------------------------------------------------------------------
-- Alias Lists with Uniqueness Invariant
--------------------------------------------------------------------------------

||| Proof that a string does not appear in a list.
public export
data NotIn : String -> List String -> Type where
  NotInNil  : NotIn x []
  NotInCons : Not (x = y) -> NotIn x ys -> NotIn x (y :: ys)

||| A list of strings where every element is unique (no duplicates).
||| The proof is structural: each element carries evidence it does not appear
||| in the tail.
public export
data UniqueList : List String -> Type where
  UNil  : UniqueList []
  UCons : NotIn x xs -> UniqueList xs -> UniqueList (x :: xs)

||| Inserting an element that is already absent preserves uniqueness.
public export
insertPreservesUnique : (x : String) -> (xs : List String) ->
                        NotIn x xs -> UniqueList xs ->
                        UniqueList (x :: xs)
insertPreservesUnique x xs notIn uniq = UCons notIn uniq

||| Removing the head of a unique list yields a unique list.
public export
tailUnique : UniqueList (x :: xs) -> UniqueList xs
tailUnique (UCons _ rest) = rest

--------------------------------------------------------------------------------
-- Entity Record
--------------------------------------------------------------------------------

||| A Bofig entity with an alias list that is proven unique.
public export
record BofigEntity where
  constructor MkBofigEntity
  entityId    : String
  primaryName : String
  entityType  : EntityType
  aliases     : List String
  aliasUnique : UniqueList aliases

--------------------------------------------------------------------------------
-- Entity Merge / Unmerge with Reversibility Proof
--------------------------------------------------------------------------------

||| Result of merging entity B into entity A: A's alias list is extended
||| with B's primary name and all of B's aliases.  The merge payload records
||| enough information to reverse the operation.
public export
record MergeResult where
  constructor MkMergeResult
  ||| The merged entity (A with extended aliases).
  merged         : BofigEntity
  ||| Aliases that were adopted from B (B's primaryName :: B's aliases).
  adoptedAliases : List String
  ||| Proof that the adopted aliases list is non-empty (at least primaryName).
  adoptedNonEmpty : So (length adoptedAliases > 0)

||| Result of unmerging: the extracted entity is reconstituted from the
||| merge payload and the remaining entity has those aliases removed.
public export
record UnmergeResult where
  constructor MkUnmergeResult
  ||| The remaining entity (A with adopted aliases removed).
  remaining : BofigEntity
  ||| The extracted entity (B reconstituted).
  extracted : BofigEntity

||| One step of `removeSome`: drop `x` if it is in the removal set, keep it
||| otherwise. Top-level (not a `case` inside `removeSome`) so that proofs can
||| split on the membership decision.
public export
removeStep : Dec (Elem x tr) -> (x : String) -> List String -> List String
removeStep (Yes _) _ rest = rest
removeStep (No  _) x rest = x :: rest

||| Remove all elements of `toRemove` from `xs`.  Pure list difference.
public export
removeSome : (toRemove : List String) -> (xs : List String) -> List String
removeSome _  []        = []
removeSome tr (x :: xs) = removeStep (isElem x tr) x (removeSome tr xs)

||| Proof that merge then unmerge on the alias list is the identity.
||| Concretely: if we append `adopted` to `original` and then remove `adopted`,
||| we get `original` back — provided `original` and `adopted` are disjoint.
|||
||| We model disjointness via `AllNotIn`: every element of `adopted` is NotIn
||| `original`.
public export
data AllNotIn : List String -> List String -> Type where
  AllNotInNil  : AllNotIn [] ys
  AllNotInCons : NotIn x ys -> AllNotIn xs ys -> AllNotIn (x :: xs) ys

||| `NotIn x ys` refutes membership of `x` in `ys`.
notInNotElem : NotIn x ys -> Not (Elem x ys)
notInNotElem NotInNil           prf         = absurd prf
notInNotElem (NotInCons neq _)  Here        = neq Refl
notInNotElem (NotInCons _ rest) (There prf) = notInNotElem rest prf

||| If every element of `as` is absent from `orig`, then no element of `orig`
||| is in `as`.
disjointFlip : AllNotIn as orig -> Elem x orig -> Not (Elem x as)
disjointFlip AllNotInNil            _      prf         = absurd prf
disjointFlip (AllNotInCons notIn _) inOrig Here        = notInNotElem notIn inOrig
disjointFlip (AllNotInCons _ rest)  inOrig (There prf) = disjointFlip rest inOrig prf

||| Removing a set from a list all of whose elements are in the set leaves
||| nothing.
removeSubset : (tr : List String) -> (xs : List String) ->
               ((x : String) -> Elem x xs -> Elem x tr) ->
               removeSome tr xs = []
removeSubset tr []        _   = Refl
removeSubset tr (x :: xs) sub with (isElem x tr)
  _ | Yes _    = removeSubset tr xs (\y, prf => sub y (There prf))
  _ | No  notE = absurd (notE (sub x Here))

||| Elements of a prefix that are all outside the removal set pass through
||| `removeSome` unchanged.
removeKeepsPrefix : (tr : List String) -> (xs : List String) -> (ys : List String) ->
                    ((x : String) -> Elem x xs -> Not (Elem x tr)) ->
                    removeSome tr (xs ++ ys) = xs ++ removeSome tr ys
removeKeepsPrefix tr []        ys _    = Refl
removeKeepsPrefix tr (x :: xs) ys keep with (isElem x tr)
  _ | Yes inTr = absurd (keep x Here inTr)
  _ | No  _    = cong (x ::) (removeKeepsPrefix tr xs ys (\y, prf => keep y (There prf)))

||| Core reversibility lemma: removeSome adopted (original ++ adopted) = original,
||| given that every element of `adopted` is not in `original`.
|||
||| The `UniqueList adopted` argument is kept for interface stability; the
||| proof does not need it.
public export
mergeUnmergeIdentity : (original : List String) -> (adopted : List String) ->
                       AllNotIn adopted original ->
                       UniqueList adopted ->
                       removeSome adopted (original ++ adopted) = original
mergeUnmergeIdentity original adopted disjoint _ =
  rewrite removeKeepsPrefix adopted original adopted (\x, inOrig => disjointFlip disjoint inOrig) in
  rewrite removeSubset adopted adopted (\x, prf => prf) in
  appendNilRightNeutral original

||| Witness type for the merge-unmerge round-trip property.
||| Given an entity A and adopted aliases, merging and then unmerging
||| yields the original alias list of A.
public export
0 MergeReversible : BofigEntity -> List String -> Type
MergeReversible entity adopted =
  removeSome adopted (aliases entity ++ adopted) = aliases entity

--------------------------------------------------------------------------------
-- Jaro-Winkler Threshold Validity
--------------------------------------------------------------------------------

||| A Jaro-Winkler similarity score in [0.0, 1.0].
public export
record JaroWinklerScore where
  constructor MkJWScore
  score : Double
  {auto 0 lower : So (score >= 0.0)}
  {auto 0 upper : So (score <= 1.0)}

||| The co-reference resolution threshold (0.85).
||| Scores strictly above this threshold are considered matches.
public export %inline
corefThreshold : Double
corefThreshold = 0.85

||| Proof that the threshold is a valid similarity metric bound:
||| it lies within [0.0, 1.0].
public export
corefThresholdValid : (So (BofigEntities.corefThreshold >= 0.0), So (BofigEntities.corefThreshold <= 1.0))
corefThresholdValid = (Oh, Oh)

||| A match decision: the score exceeds the threshold.
public export
data CorefMatch : Type where
  IsMatch    : (s : JaroWinklerScore) -> {auto 0 above : So (score s > BofigEntities.corefThreshold)} -> CorefMatch
  IsNotMatch : (s : JaroWinklerScore) -> {auto 0 below : So (not (score s > BofigEntities.corefThreshold))} -> CorefMatch

||| Proof that any CorefMatch score is strictly within (0.85, 1.0] and
||| therefore within the valid similarity range [0.0, 1.0].
public export
0 matchScoreValid : (m : CorefMatch) -> case m of
  IsMatch s    => (So (score s >= 0.0), So (score s <= 1.0))
  IsNotMatch s => (So (score s >= 0.0), So (score s <= 1.0))
matchScoreValid (IsMatch s)    = (lower s, upper s)
matchScoreValid (IsNotMatch s) = (lower s, upper s)
