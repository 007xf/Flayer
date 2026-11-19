#!/usr/bin/env python3
"""Maintainer tool: make, or check, the surround data file shipped with Flayer (third_party/audio-data/).

The release does not run this script and nothing installs its requirements. It documents how the committed file was made from the
SADIE II database and lets a maintainer prove that the committed file still equals its source apart from the dropped positions.

Requirements (a throwaway virtual environment is enough): Python 3, numpy and netCDF4 (the SOFA files are HDF5/netCDF-4).

  make   python3 scripts/make-surround-data.py SOURCE.sofa OUTPUT.sofa --date YYYY-MM-DD
  check  python3 scripts/make-surround-data.py --check SOURCE.sofa FILE.sofa

SOURCE is `D1_48K_24bit_256tap_FIR_SOFA.sofa`, the member of `D1_HRIR_SOFA.zip` of Zenodo record 12092466 (DOI 10.5281/zenodo.12092466,
version V2-2); its digest is in third_party/audio-data/index.json. The subset keeps source positions by this rule (degrees):
elevation 0 and 45 at every 5 degrees of azimuth, elevation 30 and 60 at every 15 degrees, and the pole (elevation 90): 193 positions.
Impulse responses, sampling rate, delays, listener, receiver and emitter geometry and every global attribute are copied unchanged;
`History` and `Comment` get one sentence that states the change and `DateModified` is set to the given date (Apache-2.0, section 4(b):
a prominent notice of the modification). HDF5 files carry timestamps, so a second run does not give the same bytes; `--check` therefore
compares every dimension, variable, attribute and array of the file with the source, not the bytes. The committed file's SHA-256 in
third_party/audio-data/index.json is the gate used by the packager.
"""
import argparse
import pathlib
import re
import sys

POSITIONS_KEPT = 193
CONVENTION = "SimpleFreeFieldHRIR"
# Written to the file into History and Comment; the check rebuilds the same text from the source and the date.
NOTE = ("Subset made by the Flayer project on %s: %d of %d source positions kept (elevation 0 and 45 degrees at every 5 degrees of "
        "azimuth, elevation 30 and 60 degrees at every 15 degrees, and elevation 90); impulse responses and all other data unchanged.")
DATE_PATTERN = re.compile(r"^\d{4}-\d{2}-\d{2}$")
SKIPPED_ATTRIBUTES = ("NCProperties",)  # written by the netCDF library itself, with its version and the creation time


class Failure(Exception):
    pass


def wanted(azimuth, elevation):
    """True when a source position (degrees) is part of the subset."""
    if elevation in (0.0, 45.0):
        return azimuth % 5.0 == 0.0
    if elevation in (30.0, 60.0):
        return azimuth % 15.0 == 0.0
    return elevation == 90.0


def change_note(date, kept, total):
    return NOTE % (date, kept, total)


def require_modules():
    """(numpy, netCDF4), or a Failure that says what to install and that the release does not need it."""
    try:
        import numpy
        import netCDF4
    except ImportError as error:
        raise Failure("this maintainer tool needs the Python modules numpy and netCDF4 (%s). Install them into a throwaway virtual "
                      "environment, for example: python3 -m venv ENV && ENV/bin/pip install numpy netCDF4, then run the script with "
                      "ENV/bin/python. The release build never runs this script and installs nothing." % error)
    return numpy, netCDF4


def kept_indices(numpy, positions):
    azimuth, elevation = numpy.round(positions[:, 0], 6), numpy.round(positions[:, 1], 6)
    keep = numpy.array([i for i in range(len(azimuth)) if wanted(float(azimuth[i]), float(elevation[i]))], dtype=numpy.int64)
    if len(keep) != POSITIONS_KEPT:
        raise Failure("the rule keeps %d positions, expected %d: this is not the SADIE II D1 file" % (len(keep), POSITIONS_KEPT))
    return keep


def open_source(numpy, netcdf4, path):
    source = netcdf4.Dataset(str(path), "r")
    if source.getncattr("SOFAConventions") != CONVENTION:
        raise Failure("%s: SOFAConventions is %r, expected %s" % (path, source.getncattr("SOFAConventions"), CONVENTION))
    return source


def make(source_path, output_path, date):
    numpy, netcdf4 = require_modules()
    if not DATE_PATTERN.match(date):
        raise Failure("--date must be YYYY-MM-DD, got %r" % date)
    if output_path.exists():
        raise Failure("%s exists; remove it first (the tool never overwrites)" % output_path)
    source = open_source(numpy, netcdf4, source_path)
    positions = numpy.asarray(source.variables["SourcePosition"][:], dtype=numpy.float64)
    keep = kept_indices(numpy, positions)
    total = positions.shape[0]
    note = change_note(date, len(keep), total)
    target = netcdf4.Dataset(str(output_path), "w", format=source.data_model)
    for name, dimension in source.dimensions.items():
        size = len(keep) if name == "M" else (None if dimension.isunlimited() else len(dimension))
        target.createDimension(name, size)
    for key in source.ncattrs():
        if key in SKIPPED_ATTRIBUTES:
            continue
        value = source.getncattr(key)
        if key in ("History", "Comment"):
            value = str(value).rstrip() + " " + note
        if key == "DateModified":
            value = date + " 00:00:00"
        if isinstance(value, str):
            value.encode("ascii")  # SOFA attributes are ASCII; a stray character would be a different file
        target.setncattr(key, value)
    for name, variable in source.variables.items():
        out = target.createVariable(name, variable.dtype, variable.dimensions, contiguous=True)
        for key in variable.ncattrs():
            out.setncattr(key, variable.getncattr(key))
        data = variable[:]
        if "M" in variable.dimensions:
            if variable.dimensions[0] != "M":
                raise Failure("variable %s has M as a later dimension %s; the tool handles M first only" % (name, variable.dimensions))
            data = data[keep]
        out[:] = data
    target.close()
    source.close()
    problems = compare(source_path, output_path, date=date)
    if problems:
        output_path.unlink()
        raise Failure("the written file does not equal its source:\n  " + "\n  ".join(problems))
    return len(keep), total


def compare(source_path, file_path, date=None):
    """Problems (empty = the file is the subset of the source and nothing else changed). The date defaults to the file's DateModified."""
    numpy, netcdf4 = require_modules()
    problems = []
    source = open_source(numpy, netcdf4, source_path)
    subset = netcdf4.Dataset(str(file_path), "r")
    try:
        positions = numpy.asarray(source.variables["SourcePosition"][:], dtype=numpy.float64)
        keep = kept_indices(numpy, positions)
        total = positions.shape[0]
        if date is None:
            date = str(subset.getncattr("DateModified"))[:10]
            if not DATE_PATTERN.match(date):
                return ["DateModified %r of the file is not a date" % subset.getncattr("DateModified")]
        note = change_note(date, len(keep), total)
        source_attributes = [k for k in source.ncattrs() if k not in SKIPPED_ATTRIBUTES]
        file_attributes = [k for k in subset.ncattrs() if k not in SKIPPED_ATTRIBUTES]
        if sorted(source_attributes) != sorted(file_attributes):
            problems.append("global attributes differ: only in source %s, only in file %s" % (
                sorted(set(source_attributes) - set(file_attributes)), sorted(set(file_attributes) - set(source_attributes))))
        for key in sorted(set(source_attributes) & set(file_attributes)):
            expected = source.getncattr(key)
            if key in ("History", "Comment"):
                expected = str(expected).rstrip() + " " + note
            elif key == "DateModified":
                expected = date + " 00:00:00"
            if not _equal(numpy, expected, subset.getncattr(key)):
                problems.append("global attribute %s differs" % key)
        if sorted(source.dimensions) != sorted(subset.dimensions):
            problems.append("dimensions differ: %s versus %s" % (sorted(source.dimensions), sorted(subset.dimensions)))
        for name, dimension in source.dimensions.items():
            if name in subset.dimensions:
                expected = len(keep) if name == "M" else len(dimension)
                if len(subset.dimensions[name]) != expected:
                    problems.append("dimension %s has size %d, expected %d" % (name, len(subset.dimensions[name]), expected))
        if sorted(source.variables) != sorted(subset.variables):
            problems.append("variables differ: %s versus %s" % (sorted(source.variables), sorted(subset.variables)))
        for name, variable in source.variables.items():
            if name not in subset.variables:
                continue
            other = subset.variables[name]
            if variable.dtype != other.dtype or variable.dimensions != other.dimensions:
                problems.append("variable %s: type or dimensions differ (%s %s versus %s %s)" % (name, variable.dtype, variable.dimensions, other.dtype, other.dimensions))
                continue
            if sorted(variable.ncattrs()) != sorted(other.ncattrs()):
                problems.append("variable %s: attributes differ" % name)
            else:
                for key in variable.ncattrs():
                    if not _equal(numpy, variable.getncattr(key), other.getncattr(key)):
                        problems.append("variable %s: attribute %s differs" % (name, key))
            expected = numpy.asarray(variable[:])
            if "M" in variable.dimensions:
                expected = expected[keep]
            if not numpy.array_equal(expected, numpy.asarray(other[:])):
                problems.append("variable %s: data differs from the source positions that the rule keeps" % name)
    finally:
        source.close()
        subset.close()
    return problems


def _equal(numpy, left, right):
    if isinstance(left, str) or isinstance(right, str):
        return left == right
    return numpy.array_equal(numpy.asarray(left), numpy.asarray(right))


def parse(arguments):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--check", action="store_true", help="compare FILE with SOURCE (every dimension, variable, attribute and array) instead of writing a file")
    parser.add_argument("--date", help="make only: the date of the change, YYYY-MM-DD (written to DateModified and to History/Comment)")
    parser.add_argument("source", type=pathlib.Path, help="D1_48K_24bit_256tap_FIR_SOFA.sofa from D1_HRIR_SOFA.zip")
    parser.add_argument("target", type=pathlib.Path, help="make: the file to write (must not exist); --check: the file to compare")
    args = parser.parse_args(arguments)
    if args.check and args.date:
        parser.error("--date belongs to making a file; --check reads the date from the file")
    if not args.check and not args.date:
        parser.error("--date YYYY-MM-DD is required when making a file")
    return args


def main(arguments=None):
    args = parse(sys.argv[1:] if arguments is None else arguments)
    try:
        for path in ([args.source, args.target] if args.check else [args.source]):
            if not path.is_file():
                raise Failure("not a file: %s" % path)
        if args.check:
            problems = compare(args.source, args.target)
            if problems:
                print("make-surround-data: the file differs from its source:\n  " + "\n  ".join(problems), file=sys.stderr)
                return 1
            print("%s equals %s apart from the dropped positions and the recorded change" % (args.target.name, args.source.name))
            return 0
        kept, total = make(args.source, args.target, args.date)
        print("kept %d of %d positions; the written file was checked against the source" % (kept, total))
        return 0
    except Failure as failure:
        print("make-surround-data: " + str(failure), file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
