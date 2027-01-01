// Copyright 2013-2022 Workiva Inc.
//
// Licensed under the Boost Software License (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.boost.org/LICENSE_1_0.txt
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.
//
// This software or document includes material copied from or derived
// from JSON-Schema-Test-Suite (https://github.com/json-schema-org/JSON-Schema-Test-Suite),
// Copyright (c) 2012 Julian Berman, which is licensed under the following terms:
//
//     Copyright (c) 2012 Julian Berman
//
//     Permission is hereby granted, free of charge, to any person obtaining a copy
//     of this software and associated documentation files (the "Software"), to deal
//     in the Software without restriction, including without limitation the rights
//     to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
//     copies of the Software, and to permit persons to whom the Software is
//     furnished to do so, subject to the following conditions:
//
//     The above copyright notice and this permission notice shall be included in
//     all copies or substantial portions of the Software.
//
//     THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
//     IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
//     FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
//     AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
//     LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
//     OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
//     THE SOFTWARE.

// Adapted from json_schema 5.2.2's validator.dart. Keep its schema traversal
// and reference handling while correcting numeric and format assertions.
// The pinned upstream package still parses and resolves the schema document.

import 'dart:math';

import 'package:collection/collection.dart';
import 'package:json_schema/json_schema.dart'
    show JsonSchema, SchemaType, SchemaVersion;
// These evaluation types are part of the pinned upstream implementation.
// ignore: implementation_imports
import 'package:json_schema/src/json_schema/formats/validators.dart';
// ignore: implementation_imports
import 'package:json_schema/src/json_schema/models/concrete_validation_context.dart';
// ignore: implementation_imports
import 'package:json_schema/src/json_schema/models/instance.dart';

/// Validates a compiled schema and reports the failing schema paths.
List<String> strictSchemaErrors(JsonSchema schema, Object? value) =>
    _StrictValidator(schema).validate(Instance(value), allErrors: true);

class _InvalidInstance implements Exception {
  const _InvalidInstance();
}

class _StrictValidator {
  _StrictValidator(this._rootSchema) : _refsEncountered = {};

  /// A private constructor for recursive validations.
  /// Branch evaluation can collect annotations for the parent instance.
  _StrictValidator._(
    this._rootSchema, {
    Instance? evaluatedArray,
    bool inEvaluatedPropertiesContext = false,
    Map<JsonSchema, JsonSchema>? initialDynamicParents,
    required Set<(String, Uri)> activeReferences,
  }) : _refsEncountered = activeReferences {
    if (evaluatedArray != null) _pushEvaluatedItemsContext(evaluatedArray);
    if (inEvaluatedPropertiesContext) {
      _pushEvaluatedPropertiesContext();
    }
    if (initialDynamicParents != null) {
      _dynamicParents.addAll(initialDynamicParents);
    }
  }

  // Each annotation frame belongs to one array instance. Applying a keyword
  // to an array element must never mark positions in its parent's array.
  final _evaluatedItemsContext = <({Instance instance, List<bool> items})>[];

  /// Keep track of the evaluated properties contexts in a list, treating the list as a stack.
  /// The context is a [Set] of [Instance], keeping track of the instances that have been evaluated
  /// in a given context.
  final List<Set<Instance>> _evaluatedPropertiesContext = [];

  /// Lexical and dynamic scopes align until a reference keyword is encountered.
  /// While following the reference keyword moves processing from one lexical scope into a different one,
  /// from the perspective of dynamic scope, following reference is no different from descending into a
  /// subschema present as a value. A keyword on the far side of that reference that resolves information
  /// through the dynamic scope will consider the originating side of the reference to be their dynamic parent,
  /// rather than examining the local lexically enclosing parent.
  ///
  /// https://json-schema.org/draft/2019-09/json-schema-core.html#rfc.section.7.1
  ///
  /// This Map keeps track of schemas when a reference is resolved.
  final _dynamicParents = Map<JsonSchema, JsonSchema>.identity();

  final Set<(String, Uri)> _refsEncountered;

  get _evaluatedProperties => _evaluatedPropertiesContext.isNotEmpty
      ? _evaluatedPropertiesContext.last
      : <Instance>{};

  List<String> validate(Instance instance, {bool allErrors = false}) {
    _allErrors = allErrors;
    try {
      _validate(_rootSchema, instance);
    } on _InvalidInstance {
      // Nested assertions can stop once their outcome is known.
    }
    return _errors;
  }

  static bool _typeMatch(
    SchemaType? type,
    JsonSchema schema,
    dynamic instance,
  ) {
    if (type == SchemaType.object) {
      return instance is Map;
    } else if (type == SchemaType.string) {
      return instance is String;
    } else if (type == SchemaType.integer) {
      return instance is int ||
          (schema.schemaVersion >= SchemaVersion.draft6 &&
              instance is num &&
              instance.remainder(1) == 0);
    } else if (type == SchemaType.number) {
      return instance is num;
    } else if (type == SchemaType.array) {
      return instance is List;
    } else if (type == SchemaType.boolean) {
      return instance is bool;
    } else if (type == SchemaType.nullValue) {
      return instance == null;
    }
    return false;
  }

  void _numberValidation(JsonSchema schema, Instance instance) {
    final n = instance.data as num;
    final maximum = schema.maximum;
    final minimum = schema.minimum;
    final exclusiveMaximum = schema.exclusiveMaximum;
    final exclusiveMinimum = schema.exclusiveMinimum;

    if (exclusiveMaximum != null) {
      if (n >= exclusiveMaximum) {
        _err(
          'exclusiveMaximum exceeded ($n >= $exclusiveMaximum)',
          instance.path,
          schema.path!,
        );
      }
    }
    if (maximum != null) {
      if (n > maximum) {
        _err('maximum exceeded ($n > $maximum)', instance.path, schema.path!);
      }
    }

    if (exclusiveMinimum != null) {
      if (n <= exclusiveMinimum) {
        _err(
          'exclusiveMinimum violated ($n <= $exclusiveMinimum)',
          instance.path,
          schema.path!,
        );
      }
    }
    if (minimum != null) {
      if (n < minimum) {
        _err('minimum violated ($n < $minimum)', instance.path, schema.path!);
      }
    }

    final multipleOf = schema.multipleOf;
    if (multipleOf != null && !_isDecimalMultiple(n, multipleOf)) {
      _err('multipleOf violated', instance.path, schema.path!);
    }
  }

  // JSON numbers express base-10 decimals. Compare their decimal coefficients
  // at a common scale instead of dividing binary floating-point values.
  static bool _isDecimalMultiple(num value, num divisor) {
    if (divisor <= 0) return false;
    if (value is int && divisor is int) return value.remainder(divisor) == 0;
    final (valueDigits, valueScale) = _decimalParts(value);
    final (divisorDigits, divisorScale) = _decimalParts(divisor);
    final scale = max(valueScale, divisorScale);
    final ten = BigInt.from(10);
    final numerator = valueDigits * ten.pow(scale - valueScale);
    final denominator = divisorDigits * ten.pow(scale - divisorScale);
    return numerator.remainder(denominator) == BigInt.zero;
  }

  static (BigInt, int) _decimalParts(num value) {
    final parts = value.toString().split('e');
    final digits = parts.first.split('.');
    final scale = digits.length == 1 ? 0 : digits.last.length;
    final exponent = parts.length == 1 ? 0 : int.parse(parts.last);
    return (BigInt.parse(digits.join()), scale - exponent);
  }

  void _typeValidation(JsonSchema schema, dynamic instance) {
    final typeList = schema.typeList;
    if (typeList != null && typeList.isNotEmpty) {
      if (!typeList.any((type) => _typeMatch(type, schema, instance.data))) {
        _err(
          'type: wanted $typeList got $instance',
          instance.path,
          schema.path!,
        );
      }
    }
  }

  void _constValidation(JsonSchema schema, dynamic instance) {
    if (schema.hasConst &&
        !DeepCollectionEquality().equals(instance.data, schema.constValue)) {
      _err('const violated $instance', instance.path, schema.path!);
    }
  }

  void _enumValidation(JsonSchema schema, dynamic instance) {
    final enumValues = schema.enumValues;
    if (enumValues?.isNotEmpty == true) {
      try {
        enumValues!.singleWhere(
          (v) => DeepCollectionEquality().equals(instance.data, v),
        );
      } on StateError {
        _err('enum violated $instance', instance.path, schema.path!);
      }
    }
  }

  void _stringValidation(JsonSchema schema, Instance instance) {
    final actual = instance.data.runes.length;
    final minLength = schema.minLength;
    final maxLength = schema.maxLength;
    if (maxLength is int && actual > maxLength) {
      _err(
        'maxLength exceeded ($instance vs $maxLength)',
        instance.path,
        schema.path!,
      );
    } else if (minLength is int && actual < minLength) {
      _err(
        'minLength violated ($instance vs $minLength)',
        instance.path,
        schema.path!,
      );
    }
    final pattern = schema.pattern;
    if (pattern != null && !pattern.hasMatch(instance.data)) {
      _err(
        'pattern violated ($instance vs $pattern)',
        instance.path,
        schema.path!,
      );
    }
  }

  void _itemsValidation2020(JsonSchema schema, Instance instance) {
    final int actual = instance.data.length;
    final int end = min(schema.prefixItems?.length ?? 0, actual);
    if (schema.prefixItems != null) {
      var items = schema.prefixItems;
      for (int i = 0; i < end; i++) {
        final itemInstance = Instance(
          instance.data[i],
          path: '${instance.path}/$i',
        );
        _validate(items![i], itemInstance);
        _setItemAsEvaluated(instance, i);
      }
    }

    if (schema.items != null) {
      for (int i = end; i < actual; i++) {
        final itemInstance = Instance(
          instance.data[i],
          path: '${instance.path}/$i',
        );
        _validate(schema.items!, itemInstance);
        _setItemAsEvaluated(instance, i);
      }
    }
  }

  void _itemsValidation(JsonSchema schema, Instance instance) {
    final int actual = instance.data.length;

    if (schema.schemaVersion >= SchemaVersion.draft2020_12) {
      _itemsValidation2020(schema, instance);
    } else {
      final singleSchema = schema.items;
      if (singleSchema != null) {
        instance.data.asMap().forEach((index, item) {
          final itemInstance = Instance(item, path: '${instance.path}/$index');
          _validate(singleSchema, itemInstance);
          _setItemAsEvaluated(instance, index);
        });
      } else {
        final items = schema.itemsList;

        if (items != null) {
          final expected = items.length;
          final end = min(expected, actual);
          // All the items have been evaluated somewhere else, or they will be evaluated upto the end count.
          for (int i = 0; i < end; i++) {
            final schema = items[i];
            if (schema == null) {
              throw StateError("Undefined schema $schema encountered");
            }
            final itemInstance = Instance(
              instance.data[i],
              path: '${instance.path}/$i',
            );
            _validate(schema, itemInstance);
            _setItemAsEvaluated(instance, i);
          }
          final additionalItemsSchema = schema.additionalItemsSchema;
          final additionalItemsBool = schema.additionalItemsBool;
          if (additionalItemsSchema != null) {
            for (int i = end; i < actual; i++) {
              final itemInstance = Instance(
                instance.data[i],
                path: '${instance.path}/$i',
              );
              _validate(additionalItemsSchema, itemInstance);
              _setItemAsEvaluated(instance, i);
            }
          } else if (additionalItemsBool != null) {
            if (!additionalItemsBool && actual > end) {
              _err(
                'additionalItems false',
                instance.path,
                '${schema.path!}/additionalItems',
              );
            } else {
              // All the items in this list have been evaluated.
              _evaluatedItems(instance)?.fillRange(0, actual, true);
            }
          }
        }
      }
    }

    final maxItems = schema.maxItems;
    final minItems = schema.minItems;
    if (maxItems is int && actual > maxItems) {
      _err(
        'maxItems exceeded ($actual vs $maxItems)',
        instance.path,
        schema.path!,
      );
    } else if (minItems is int && actual < minItems) {
      _err(
        'minItems violated ($actual vs $minItems)',
        instance.path,
        schema.path!,
      );
    }

    if (schema.uniqueItems) {
      final end = instance.data.length;
      final penultimate = end - 1;
      for (int i = 0; i < penultimate; i++) {
        for (int j = i + 1; j < end; j++) {
          if (DeepCollectionEquality().equals(
            instance.data[i],
            instance.data[j],
          )) {
            _err(
              'uniqueItems violated: $instance [$i]==[$j]',
              instance.path,
              schema.path!,
            );
          }
        }
      }
    }

    if (schema.contains != null) {
      final maxContains = schema.maxContains;
      final minContains = schema.minContains;

      var containsItems = [];
      for (var i = 0; i < instance.data.length; i++) {
        var item = instance.data[i];
        final res = _validateAndCaptureEvaluations(
          schema.contains,
          Instance(item, path: '${instance.path}/$i'),
        );
        if (res) {
          _setItemAsEvaluated(instance, i);
          containsItems.add(item);
        }
      }
      if (minContains is int && containsItems.length < minContains) {
        _err('minContains violated: $instance', instance.path, schema.path!);
      }
      if (maxContains is int && containsItems.length > maxContains) {
        _err('maxContains violated: $instance', instance.path, schema.path!);
      }
      if (containsItems.isEmpty && !(minContains is int && minContains == 0)) {
        _err('contains violated: $instance', instance.path, schema.path!);
      }
    }
  }

  _validateUnevaluatedItems(JsonSchema schema, Instance instance) {
    final unevaluatedItems = schema.unevaluatedItems;
    if (unevaluatedItems != null) {
      final evaluated = _evaluatedItems(instance)!;
      if (unevaluatedItems.schemaBool != null) {
        if (unevaluatedItems.schemaBool == false && evaluated.contains(false)) {
          _err(
            'unevaluatedItems false',
            instance.path,
            '${schema.path!}/unevaluatedItems',
          );
        }
      } else {
        for (int i = 0; i < evaluated.length; i++) {
          if (!evaluated[i]) {
            final itemInstance = Instance(
              instance.data[i],
              path: '${instance.path}/$i',
            );
            _validate(unevaluatedItems, itemInstance);
          }
        }
      }
      evaluated.fillRange(0, evaluated.length, true);
    }
  }

  /// Helper function to capture the number of evaluatedItems and update the local count.
  bool _validateAndCaptureEvaluations(JsonSchema? s, Instance instance) {
    final validator = _StrictValidator._(
      s!,
      evaluatedArray: _evaluatedItems(instance) != null ? instance : null,
      inEvaluatedPropertiesContext: _isInEvaluatedPropertiesContext,
      initialDynamicParents: _dynamicParents,
      activeReferences: _refsEncountered,
    );
    final isValid = validator.validate(instance).isEmpty;
    if (isValid) {
      _mergeEvaluatedItems(instance, validator._evaluatedItems(instance));
      if (_isInEvaluatedPropertiesContext) {
        validator._evaluatedProperties.forEach((e) => _addEvaluatedProp(e));
      }
    }
    return isValid;
  }

  _validateAllOf(JsonSchema schema, Instance instance) {
    if (!schema.allOf.every(
      (s) => _validateAndCaptureEvaluations(s, instance),
    )) {
      _err(
        '${schema.path}: allOf violated $instance',
        instance.path,
        '${schema.path!}/allOf',
      );
    }
  }

  void _validateAnyOf(JsonSchema schema, Instance instance) {
    bool anyOfValid = false;
    if (_evaluatedItems(instance) == null && !_isInEvaluatedPropertiesContext) {
      anyOfValid = schema.anyOf.any(
        (s) => _validateAndCaptureEvaluations(s, instance),
      );
    } else {
      // `any` will short circuit on the first successful subschema. Each sub-schema needs to be evaluated
      // to properly account for evaluated properties and items.
      anyOfValid = schema.anyOf.fold(false, (previousValue, s) {
        final result = _validateAndCaptureEvaluations(s, instance);
        return previousValue || result;
      });
    }
    if (!anyOfValid) {
      // TODO: deal with /anyOf
      _err(
        '${schema.path}/anyOf: anyOf violated ($instance, ${schema.anyOf})',
        instance.path,
        '${schema.path!}/anyOf',
      );
    }
  }

  void _validateOneOf(JsonSchema schema, Instance instance) {
    try {
      schema.oneOf
          .map((s) => _validateAndCaptureEvaluations(s, instance))
          .singleWhere((s) => s);
    } on StateError catch (notOneOf) {
      // TODO consider passing back validation errors from sub-validations
      _err(
        '${schema.path}/oneOf: violated ${notOneOf.message}',
        instance.path,
        '${schema.path!}/oneOf',
      );
    }
  }

  void _validateNot(JsonSchema schema, Instance instance) {
    final validator = _StrictValidator._(
      schema.notSchema!,
      initialDynamicParents: _dynamicParents,
      activeReferences: _refsEncountered,
    );
    if (validator.validate(instance).isEmpty) {
      _err(
        '${schema.notSchema?.path}: not violated',
        instance.path,
        schema.notSchema!.path!,
      );
    }
  }

  void _validateFormat(JsonSchema schema, Instance instance) {
    // Non-strings in formats should be ignored.
    if (instance.data is! String) return;

    final validator = defaultFormatValidators[schema.format];

    if (validator == null) {
      // Don't attempt to validate unknown formats.
      return;
    }

    validator(
      ConcreteValidationContext(
        instance.path,
        schema.path!,
        _err,
        _warn,
        schema.schemaVersion,
      ),
      instance.data,
    );
  }

  void _objectPropertyValidation(JsonSchema schema, Instance instance) {
    final propMustValidate =
        schema.additionalPropertiesBool != null &&
        !schema.additionalPropertiesBool!;

    instance.data.forEach((k, v) {
      // Validate property names against the provided schema, if any.
      final propertyNamesSchema = schema.propertyNamesSchema;
      if (propertyNamesSchema != null) {
        final propertyNamesInstance = Instance(k, path: '${instance.path}/$k');
        _validate(propertyNamesSchema, propertyNamesInstance);
      }

      final newInstance = Instance(v, path: '${instance.path}/$k');

      bool propCovered = false;
      final JsonSchema? propSchema = schema.properties[k];
      if (propSchema != null) {
        _validate(propSchema, newInstance);
        propCovered = true;
      }

      schema.patternProperties.forEach((regex, patternSchema) {
        if (regex.hasMatch(k)) {
          _validate(patternSchema, newInstance);
          propCovered = true;
        }
      });

      if (propCovered) {
        _addEvaluatedProp(newInstance);
      } else {
        final additionalPropertiesSchema = schema.additionalPropertiesSchema;
        if (additionalPropertiesSchema != null) {
          _validate(additionalPropertiesSchema, newInstance);
          _addEvaluatedProp(newInstance);
        } else if (propMustValidate) {
          _err(
            'unallowed additional property $k',
            instance.path,
            '${schema.path!}/additionalProperties',
          );
        } else if (schema.additionalPropertiesBool == true) {
          _addEvaluatedProp(newInstance);
        }
      }
    });
  }

  void _propertyDependenciesValidation(JsonSchema schema, Instance instance) {
    schema.propertyDependencies.forEach((k, dependencies) {
      if (instance.data.containsKey(k)) {
        if (!dependencies.every((prop) => instance.data.containsKey(prop))) {
          _err(
            'prop $k => $dependencies required',
            instance.path,
            '${schema.path!}/dependencies',
          );
        } else {
          _addEvaluatedProp(instance);
        }
      }
    });
  }

  void _schemaDependenciesValidation(JsonSchema schema, Instance instance) {
    schema.schemaDependencies.forEach((k, otherSchema) {
      if (instance.data.containsKey(k)) {
        if (!_validateAndCaptureEvaluations(otherSchema, instance)) {
          _err(
            'prop $k violated schema dependency',
            instance.path,
            otherSchema.path!,
          );
        } else {
          _addEvaluatedProp(instance);
        }
      }
    });
  }

  void _objectValidation(JsonSchema schema, Instance instance) {
    // Min / Max Props
    final numProps = instance.data.length;
    final minProps = schema.minProperties;
    final maxProps = schema.maxProperties;
    if (numProps < minProps) {
      _err(
        'minProperties violated ($numProps < $minProps)',
        instance.path,
        schema.path!,
      );
    } else if (maxProps != null && numProps > maxProps) {
      _err(
        'maxProperties violated ($numProps > $maxProps)',
        instance.path,
        schema.path!,
      );
    }

    // Required Properties
    if (schema.requiredProperties != null) {
      for (final prop in schema.requiredProperties!) {
        if (!instance.data.containsKey(prop)) {
          // One error for the root object that contains the missing property.
          _err(
            'required prop missing: $prop from $instance',
            instance.path,
            '${schema.path!}/required',
          );
          // Another error for the property on the root object. (Allows consumers to identify errors for individual fields)
          _err(
            'required prop missing: $prop from $instance',
            '${instance.path}/$prop',
            '${schema.path!}/required',
          );
        }
      }
    }

    _objectPropertyValidation(schema, instance);

    _propertyDependenciesValidation(schema, instance);

    _schemaDependenciesValidation(schema, instance);

    final unevaluatedProperties = schema.unevaluatedProperties;
    if (unevaluatedProperties != null) {
      if (schema.unevaluatedProperties?.schemaBool == true) {
        instance.data.forEach((k, v) {
          var i = Instance(v, path: '${instance.path}/$k');
          _addEvaluatedProp(i);
        });
      } else {
        instance.data.forEach((k, v) {
          var i = Instance(v, path: '${instance.path}/$k');
          if (!_evaluatedProperties.contains(i)) {
            _validate(unevaluatedProperties, i);
          }
        });
      }
    }
  }

  /// Find the furthest away parent [JsonSchema] the that is a recursive anchor
  /// or null of there is no recursiveAnchor found.
  JsonSchema? _findAnchorParent(JsonSchema schema) {
    JsonSchema? lastFound = schema.recursiveAnchor ? schema : null;
    JsonSchema? possibleAnchor = _dynamicParents[schema] ?? schema.parent;
    final seen = Set<JsonSchema>.identity();
    while (possibleAnchor != null && seen.add(possibleAnchor)) {
      if (possibleAnchor.recursiveAnchor) {
        lastFound = possibleAnchor;
      }
      possibleAnchor = _dynamicParents[possibleAnchor] ?? possibleAnchor.parent;
    }
    return lastFound;
  }

  // Traverse up the dynamic path, starting at schema, for the furthest most dynamicAnchor.
  JsonSchema? _findDynamicAnchorParent(JsonSchema schema, String? anchorName) {
    if (anchorName == null) {
      return null;
    }
    JsonSchema? lastFound;
    JsonSchema? parent = schema;
    final seen = Set<JsonSchema>.identity();
    while (parent != null && seen.add(parent)) {
      var nextCandidate = parent.resolveDynamicAnchor(anchorName);
      if (nextCandidate != null) {
        lastFound = nextCandidate;
      }
      parent = _dynamicParents[parent] ?? parent.parent;
    }
    return lastFound;
  }

  /// A helper function to deal with infinite loops at evaluation time.
  /// If we see the same data/ref pair twice, we're in a loop.
  void _withRefScope(Uri refScope, Instance instance, void Function() fn) {
    final key = (instance.path, refScope);
    if (!_refsEncountered.add(key)) {
      // Throw if cycle is detected while evaluating refs.
      throw FormatException('Cycle detected at path: "$refScope"');
    }
    try {
      fn();
    } finally {
      _refsEncountered.remove(key);
    }
  }

  void _validate(JsonSchema schema, Instance instance) {
    final trackItems = instance.data is List && schema.unevaluatedItems != null;
    final trackProperties = schema.unevaluatedProperties != null;
    if (trackItems) _pushEvaluatedItemsContext(instance);
    if (trackProperties) _pushEvaluatedPropertiesContext();
    try {
      _validateSchema(schema, instance);
    } finally {
      if (trackItems) {
        final checked = _evaluatedItemsContext.removeLast();
        _mergeEvaluatedItems(instance, checked.items);
      }
      if (trackProperties) _popEvaluatedPropertiesContext();
    }
  }

  void _validateSchema(JsonSchema schema, Instance instance) {
    /// If the [JsonSchema] being validated is a ref, pull the ref
    /// from the [refMap] instead.
    if (schema.ref case final reference?) {
      _withRefScope(reference, instance, () {
        final nextSchema = _resolveReference(schema, reference);
        final prevParent = _setDynamicParent(nextSchema, schema);
        _validate(nextSchema, instance);
        _setDynamicParent(nextSchema, prevParent);
      });
      // We're not supposed to evaluate other properties in drafts before 2019.
      if (schema.schemaVersion < SchemaVersion.draft2019_09) {
        return;
      }
    }

    /// If the [JsonSchema] being validated is a recursiveRef, pull the ref
    /// from the [refMap] instead.
    if (schema.recursiveRef case final reference?) {
      _withRefScope(reference, instance, () {
        var nextSchema = _resolveReference(schema, reference);
        if (nextSchema.recursiveAnchor == true) {
          nextSchema = _findAnchorParent(nextSchema) ?? nextSchema;
          _validate(nextSchema, instance);
        } else {
          final prevParent = _setDynamicParent(nextSchema, schema);
          _validate(nextSchema, instance);
          _setDynamicParent(nextSchema, prevParent);
        }
      });
      if (schema.schemaVersion < SchemaVersion.draft2019_09) {
        return;
      }
    }

    if (schema.dynamicRef case final reference?) {
      _withRefScope(reference, instance, () {
        final nextSchema = _resolveReference(schema, reference);
        var anchorParent = _findDynamicAnchorParent(
          schema,
          nextSchema.dynamicAnchor,
        );
        if (anchorParent != null) {
          _validate(anchorParent, instance);
        } else {
          final prevParent = _setDynamicParent(nextSchema, schema);
          _validate(nextSchema, instance);
          _setDynamicParent(nextSchema, prevParent);
        }
      });
    }

    /// If the [JsonSchema] is a bool, always return this value.
    if (schema.schemaBool != null) {
      if (schema.schemaBool == false) {
        _err(
          'schema is a boolean == false, this schema will never validate. Instance: $instance',
          instance.path,
          schema.path!,
        );
      }
      return;
    }

    _ifThenElseValidation(schema, instance);
    _typeValidation(schema, instance);
    _constValidation(schema, instance);
    _enumValidation(schema, instance);
    if (instance.data is List) _itemsValidation(schema, instance);
    if (instance.data is String) _stringValidation(schema, instance);
    if (instance.data is num) _numberValidation(schema, instance);
    if (schema.allOf.isNotEmpty) _validateAllOf(schema, instance);
    if (schema.anyOf.isNotEmpty) _validateAnyOf(schema, instance);
    if (schema.oneOf.isNotEmpty) _validateOneOf(schema, instance);
    if (schema.notSchema != null) _validateNot(schema, instance);
    if (instance.data is List) _validateUnevaluatedItems(schema, instance);
    if (schema.format != null) _validateFormat(schema, instance);
    if (instance.data is Map) _objectValidation(schema, instance);
  }

  bool _ifThenElseValidation(JsonSchema schema, Instance instance) {
    if (schema.ifSchema != null) {
      if (_validateAndCaptureEvaluations(schema.ifSchema, instance)) {
        // Bail out early if no "then" is specified.
        if (schema.thenSchema == null) return true;
        if (!_validateAndCaptureEvaluations(schema.thenSchema, instance)) {
          _err(
            '${schema.path}/then: then violated ($instance, ${schema.thenSchema})',
            instance.path,
            '${schema.path!}/then',
          );
        }
      } else {
        // Bail out early if no "else" is specified.
        if (schema.elseSchema == null) return true;
        if (!_validateAndCaptureEvaluations(schema.elseSchema, instance)) {
          _err(
            '${schema.path}/else: else violated ($instance, ${schema.elseSchema})',
            instance.path,
            '${schema.path!}/else',
          );
        }
      }
      // Return early since we recursively call _validate in these cases.
      return true;
    }
    return false;
  }

  void _pushEvaluatedItemsContext(Instance instance) {
    _evaluatedItemsContext.add((
      instance: instance,
      items: List<bool>.filled((instance.data as List).length, false),
    ));
  }

  List<bool>? _evaluatedItems(Instance instance) {
    final frame = _evaluatedItemsContext.lastOrNull;
    return frame != null && identical(frame.instance, instance)
        ? frame.items
        : null;
  }

  void _setItemAsEvaluated(Instance instance, int position) {
    _evaluatedItems(instance)?[position] = true;
  }

  void _mergeEvaluatedItems(Instance instance, List<bool>? annotations) {
    final evaluated = _evaluatedItems(instance);
    if (evaluated == null || annotations == null) return;
    for (var i = 0; i < annotations.length; i++) {
      if (annotations[i]) evaluated[i] = true;
    }
  }

  //////
  // Helper functions to deal with unevaluatedProperties.
  //////

  _pushEvaluatedPropertiesContext() {
    _evaluatedPropertiesContext.add(<Instance>{});
  }

  _popEvaluatedPropertiesContext() {
    var last = _evaluatedPropertiesContext.removeLast();
    if (_evaluatedPropertiesContext.isNotEmpty) {
      _evaluatedPropertiesContext.last.addAll(last);
    }
  }

  bool get _isInEvaluatedPropertiesContext =>
      _evaluatedPropertiesContext.isNotEmpty;

  void _addEvaluatedProp(Instance i) {
    if (_evaluatedPropertiesContext.isNotEmpty) {
      var context = _evaluatedPropertiesContext.last;
      context.add(i);
    }
  }

  JsonSchema? _setDynamicParent(JsonSchema child, JsonSchema? dynamicParent) {
    final oldParent = _dynamicParents.remove(child);
    if (dynamicParent != null) {
      _dynamicParents[child] = dynamicParent;
    } else {
      _dynamicParents.remove(child);
    }
    return oldParent;
  }

  void _err(String _, String _, String schemaPath) {
    _errors.add(schemaPath.replaceFirst('#', ''));
    if (!_allErrors) throw const _InvalidInstance();
  }

  void _warn(String _, String _, String _) {}

  final JsonSchema _rootSchema;
  final _errors = <String>[];
  late bool _allErrors;
}

/// Resolve the pointer's document first, then apply RFC 6901 token decoding
/// before looking up any object key. The upstream resolver tries literal keys
/// first, which can select a different schema when escaped keys collide.
JsonSchema _resolveReference(JsonSchema source, Uri reference) {
  final fragment = reference.fragment;
  if (!fragment.startsWith('/')) return source.resolvePath(reference);

  final base = source.resolvePath(reference.replace(fragment: ''));
  final tokens = fragment.substring(1).split('/').map((token) {
    if (_invalidPointerEscape.hasMatch(token)) {
      throw const FormatException('Invalid JSON Schema pointer');
    }
    return token.replaceAll('~1', '/').replaceAll('~0', '~');
  });
  Object? raw = base.schemaMap;
  Object? compiled = base;
  for (final token in tokens) {
    raw = _pointerChild(raw, token);
    compiled = switch (compiled) {
      final JsonSchema node => _schemaChild(node, token),
      _ => _pointerChild(compiled, token),
    };
  }
  if (compiled is JsonSchema &&
      const DeepCollectionEquality().equals(
        raw,
        compiled.schemaMap ?? compiled.schemaBool,
      )) {
    return compiled;
  }

  // The upstream compiler also indexes schemas under extension keywords.
  // Only trust that lookup when it matches the decoded pointer's raw target.
  if (raw is Map || raw is bool) {
    final target = source.resolvePath(reference);
    if (const DeepCollectionEquality().equals(
      raw,
      target.schemaMap ?? target.schemaBool,
    )) {
      return target;
    }
  }
  throw const FormatException('Could not resolve JSON Schema pointer');
}

final _invalidPointerEscape = RegExp(r'~(?![01])');
final _pointerIndex = RegExp(r'^(0|[1-9][0-9]*)$');

Object? _pointerChild(Object? value, String token) => switch (value) {
  final Map map => map[token],
  final List list when _pointerIndex.hasMatch(token) => list.elementAtOrNull(
    int.tryParse(token) ?? list.length,
  ),
  _ => null,
};

Object? _schemaChild(JsonSchema schema, String token) => switch (token) {
  r'$defs' => schema.defs,
  'definitions' => schema.definitions,
  'properties' => schema.properties,
  'patternProperties' => {
    for (final entry in schema.patternProperties.entries)
      entry.key.pattern: entry.value,
  },
  'dependencies' || 'dependentSchemas' => schema.schemaDependencies,
  'propertyNames' => schema.propertyNamesSchema,
  'additionalProperties' => schema.additionalPropertiesSchema,
  'unevaluatedProperties' => schema.unevaluatedProperties,
  'items' => schema.items ?? schema.itemsList,
  'prefixItems' => schema.prefixItems,
  'additionalItems' => schema.additionalItemsSchema,
  'unevaluatedItems' => schema.unevaluatedItems,
  'contains' => schema.contains,
  'allOf' => schema.allOf,
  'anyOf' => schema.anyOf,
  'oneOf' => schema.oneOf,
  'not' => schema.notSchema,
  'if' => schema.ifSchema,
  'then' => schema.thenSchema,
  'else' => schema.elseSchema,
  _ => null,
};
