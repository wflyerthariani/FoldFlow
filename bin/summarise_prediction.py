"""Build one row of the run summary for a single prediction.

Each prediction is the leaf of a chain: an input structure became a backbone, the backbone
became a designed sequence, the sequence was folded back. This script writes that chain out
as one CSV row - where it came from, how it scored, and where every product on the way is
published - so the whole run can be read as a table.

One row is emitted per invocation; the workflow merges them with collectFile().
"""

import argparse
import csv
import json
import re
import sys
from pathlib import Path

# Column order: ancestry, then scores, then the products each row points at.
COLUMNS = [
    "design_id",
    "prediction_id",
    "backbone_tool",
    "backbone_index",
    "sequence_tool",
    "sequence_index",
    "predictor",
    "lineage",
    "plddt_mean",
    "ranking_score",
    "top_model",
    "ptm",
    "iptm",
    "fraction_disordered",
    "has_clash",
    "mpnn_score",
    "mpnn_global_score",
    "mpnn_seq_recovery",
    "mpnn_confidence",
    "mpnn_ligand_confidence",
    "sequence_length",
    "sequence",
    "backbone_pdb",
    "sequence_fasta",
    "predicted_structure",
    "scores_file",
]

# e.g. rfdiffusion_1_mpnn_2_ligandmpnn
SEQ_ID = re.compile(r"^(?P<bb_tool>[a-z0-9]+)_(?P<bb_idx>\d+)_mpnn_(?P<seq_idx>\d+)_(?P<seq_tool>[a-z0-9]+)$")


def mean_plddt(pdb_path):
    """Mean per-residue pLDDT, read from the B-factor column.

    Both predictors write pLDDT there - AlphaFold 2 natively, AlphaFold 3 via the mmCIF
    B_iso field that gemmi carries into the PDB - so this is the one score directly
    comparable across them. CA atoms only, since every atom in a residue repeats its value.
    """
    values = []
    try:
        with open(pdb_path) as handle:
            for line in handle:
                if line.startswith(("ATOM", "HETATM")) and line[12:16].strip() == "CA":
                    try:
                        values.append(float(line[60:66]))
                    except ValueError:
                        continue
    except OSError:
        return None
    return round(sum(values) / len(values), 2) if values else None


def pick_structure(structures, predictor):
    """The one structure that represents this prediction.

    AlphaFold 2 emits 15 files per sequence (5 models x ranked/relaxed/unrelaxed); the
    summary tracks the top-ranked one. AlphaFold 3 emits a single top model already.
    """
    paths = [Path(s) for s in structures]
    if not paths:
        return None
    if predictor == "alphafold3":
        preferred = [p for p in paths if p.name.startswith("model_")]
    else:
        preferred = [p for p in paths if "ranked_0" in p.name]
    return (preferred or sorted(paths))[0]


def read_scores(score_files, predictor):
    """Pull the headline numbers out of whichever score file this predictor wrote."""
    out = {}
    chosen = None
    for raw in score_files:
        path = Path(raw)
        name = path.name
        if predictor == "alphafold3" and name.startswith("summary_confidences_"):
            chosen = path
        elif predictor == "alphafold" and name.startswith("ranking_debug"):
            chosen = path
    if chosen is None:
        return out, None

    try:
        data = json.loads(chosen.read_text())
    except (OSError, json.JSONDecodeError):
        return out, chosen

    if predictor == "alphafold3":
        for key in ("ranking_score", "ptm", "iptm", "fraction_disordered", "has_clash"):
            if data.get(key) is not None:
                out[key] = data[key]
    else:
        # ranking_debug.json: {"plddts": {model: value}, "order": [best, ...]}.
        # Deliberately NOT written to ranking_score: AlphaFold 2 ranks by mean pLDDT on a
        # 0-100 scale, while AlphaFold 3's ranking_score is a composite on 0-1. Mixing the
        # two in one column would make the table unsortable. The comparable number for
        # both predictors is plddt_mean; the full per-model breakdown stays available
        # through the scores_file column.
        order = data.get("order") or []
        if order:
            out["top_model"] = order[0]
    return out, chosen


def read_sequence(fasta_path):
    """Sequence plus whatever metrics the MPNN tool wrote into the FASTA header.

    ProteinMPNN writes score/global_score/seq_recovery; LigandMPNN writes
    overall_confidence/ligand_confidence/seq_rec. Both use `key=value` pairs.
    """
    out = {}
    if not fasta_path:
        return out
    try:
        lines = Path(fasta_path).read_text().strip().splitlines()
    except OSError:
        return out
    header = next((l for l in lines if l.startswith(">")), "")
    sequence = "".join(l.strip() for l in lines if not l.startswith(">"))

    fields = dict(re.findall(r"([A-Za-z_]+)\s*=\s*([-\d.]+)", header))
    mapping = {
        "mpnn_score": "score",
        "mpnn_global_score": "global_score",
        "mpnn_seq_recovery": "seq_recovery",
        "mpnn_confidence": "overall_confidence",
        "mpnn_ligand_confidence": "ligand_confidence",
    }
    for column, key in mapping.items():
        if key in fields:
            out[column] = fields[key]
    # LigandMPNN spells recovery differently.
    if "mpnn_seq_recovery" not in out and "seq_rec" in fields:
        out["mpnn_seq_recovery"] = fields["seq_rec"]

    if sequence:
        out["sequence"] = sequence
        out["sequence_length"] = len(sequence.replace("/", "").replace(":", ""))
    return out


def published(outdir, design_id, stage, filename):
    """Where a product is published.

    The convention in conf/modules.config is <outdir>/<design_id>/<stage>/, but an
    executor config whose `withName` selector collides with the one in modules.config
    replaces its publishDir, dropping the design_id level (BoltzGen does this on at
    least one site - see Known issues in the README). Prefer whichever path is really
    there, so the column always points at something that exists.
    """
    if not filename:
        return ""
    conventional = Path(outdir) / design_id / stage / filename
    flattened = Path(outdir) / stage / filename
    if not conventional.exists() and flattened.exists():
        return str(flattened)
    return str(conventional)


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--meta", required=True, help="JSON of the Nextflow meta map")
    ap.add_argument("--predictor", required=True, choices=["alphafold", "alphafold3"])
    ap.add_argument("--structures", nargs="*", default=[], help="predicted structure files")
    ap.add_argument("--scores", nargs="*", default=[], help="score JSON files, if any")
    ap.add_argument("--sequence", help="the designed sequence FASTA")
    ap.add_argument("--outdir", default="results", help="publish root, for the path columns")
    ap.add_argument("--output", required=True, help="CSV file to write (header + one row)")
    args = ap.parse_args(argv)

    meta = json.loads(args.meta)
    design_id = meta.get("id", "design")
    seq_id = meta.get("seq_id") or ""

    row = {c: "" for c in COLUMNS}
    row["design_id"] = design_id
    row["predictor"] = args.predictor
    row["lineage"] = meta.get("lineage", "")

    # Ancestry is encoded in the sequence filename, which every upstream tool contributed to.
    match = SEQ_ID.match(seq_id)
    if match:
        row["backbone_tool"] = match.group("bb_tool")
        row["backbone_index"] = match.group("bb_idx")
        row["sequence_tool"] = match.group("seq_tool")
        row["sequence_index"] = match.group("seq_idx")
    row["prediction_id"] = f"{seq_id}_{args.predictor}" if seq_id else args.predictor

    structure = pick_structure(args.structures, args.predictor)
    if structure is not None:
        row["plddt_mean"] = mean_plddt(structure) or ""
        row["predicted_structure"] = published(
            args.outdir, design_id, args.predictor, structure.name)

    scores, score_file = read_scores(args.scores, args.predictor)
    row.update({k: v for k, v in scores.items() if k in row})
    if score_file is not None:
        row["scores_file"] = published(args.outdir, design_id, args.predictor, score_file.name)

    row.update({k: v for k, v in read_sequence(args.sequence).items() if k in row})
    if args.sequence:
        row["sequence_fasta"] = published(
            args.outdir, design_id, row["sequence_tool"] or "", Path(args.sequence).name)

    backbone_file = meta.get("backbone_file", "")
    if backbone_file:
        row["backbone_pdb"] = published(
            args.outdir, design_id, row["backbone_tool"] or "", backbone_file)

    with open(args.output, "w", newline="") as handle:
        writer = csv.DictWriter(handle, fieldnames=COLUMNS)
        writer.writeheader()
        writer.writerow(row)
    return 0


if __name__ == "__main__":
    sys.exit(main())
