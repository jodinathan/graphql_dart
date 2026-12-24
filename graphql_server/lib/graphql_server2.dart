import 'dart:async';
import 'dart:collection' show HashSet;
import 'package:collection/collection.dart'
    show IdentityEquality, IterableExtension, ListEquality;
import 'package:graphql_parser2/graphql_parser2.dart';
import 'package:graphql_schema2/graphql_schema2.dart';
import 'package:tuple/tuple.dart';
import 'introspection.dart';

export 'src/document_limits.dart';

/// Transforms any [Map] into `Map<String, dynamic>`.
Map<String, dynamic> foldToStringDynamic(Map? map) {
  if (map == null) {
    return {};
  }
  return map.keys.fold<Map<String, dynamic>>(
      <String, dynamic>{}, (out, k) => out..[k.toString()] = map[k]);
}

class JsonPathArgument {
  JsonPathArgument(
      this.path, this.definition, this.defaultValue, this.variableValues)
      : _spl = path.split('.') {
    if (_spl.isEmpty || _spl.length < 2 || _spl.first != r'$') {
      throw GraphQLRequestException.fromMessage(
          'Bad json path "$path": it must start '
          r"with '$.'.");
    }

    _spl.removeAt(0);
  }

  final String path;
  final Map<String, dynamic> variableValues;
  final List<String> _spl;
  final dynamic defaultValue;
  Iterable<String> get splitted => _spl;
  final VariableDefinitionContext definition;

  void complete(dynamic value) {
    variableValues[definition.variable.name] = value ?? defaultValue;
  }

  @override
  String toString() => 'JsonPathArgumnet($path)';
}

/// Uma descida da validação de campos: o tipo percorrido, o tipo do campo de
/// onde se desceu e o grupo de campos cuja seleção é percorrida.
typedef _FieldVisit = (
  GraphQLObjectType,
  GraphQLObjectType?,
  List<SelectionContext>
);

/// A Dart implementation of a GraphQL server.
class GraphQL {
  /// Any custom types to include in introspection information.
  final List<GraphQLType> customTypes = [];

  /// An optional callback that can be used to resolve fields from objects that are not [Map]s,
  /// when the related field has no resolver.
  final FutureOr<T> Function<T>(T, String?, Map<String, dynamic>)?
      defaultFieldResolver;

  late GraphQLSchema _schema;
  final Map<GraphQLType, Iterable<GraphQLType>> subtypes;
  late CollectTypes _collectTypes;

  /// Se o documento que seleciona um campo inexistente no tipo é recusado
  /// com [GraphQLRequestException] antes de qualquer resolvedor rodar.
  /// Desligado, o campo some da resposta sem erro.
  final bool rejectUnknownFields;

  GraphQL(this._schema,
      {bool introspect = true,
      this.defaultFieldResolver,
      this.subtypes = const {},
      List<GraphQLType> customTypes = const <GraphQLType>[],
      this.rejectUnknownFields = false}) {
    if (customTypes.isNotEmpty == true) {
      this.customTypes.addAll(customTypes);
    }

    _collectTypes = CollectTypes(_schema, [...this.customTypes]);

    var allTypes = _collectTypes.types.toList();

    if (introspect) {
      _schema = _collectTypes.reflectSchema(_schema, allTypes);
    }

    for (var type in allTypes.toSet()) {
      if (!this.customTypes.contains(type)) {
        if (type != null) {
          this.customTypes.add(type);
        }
      }
    }

    if (_schema.queryType != null) {
      this.customTypes.add(_schema.queryType!);
    }
    if (_schema.mutationType != null) {
      this.customTypes.add(_schema.mutationType!);
    }
    if (_schema.subscriptionType != null) {
      this.customTypes.add(_schema.subscriptionType!);
    }
  }

  GraphQLType convertType(TypeContext ctx,
      {bool usePolymorphicName = false,
      Iterable<GraphQLObjectType> parents = const []}) {
    var listType = ctx.listType;
    var typeName = ctx.typeName;
    if (listType != null) {
      var convert = convertType(listType.innerType);
      return GraphQLListType(convert);
    } else if (typeName != null) {
      final name = typeName.name;

      usePolymorphicName = usePolymorphicName && parents.isNotEmpty;

      if (usePolymorphicName) {
        final ret = customTypes.firstWhereOrNull((t) {
          if (t is GraphQLObjectType) {
            return t.polymorphicName == name &&
                parents.any((p) => p.possibleTypes.contains(t));
          }

          return false;
        });

        if (ret != null) {
          return ret;
        }
      }

      switch (name) {
        case 'Int':
          return graphQLInt;
        case 'Float':
          return graphQLFloat;
        case 'String':
          return graphQLString;
        case 'Boolean':
          return graphQLBoolean;
        case 'ID':
          return graphQLId;
        case 'Date':
        case 'DateTime':
          return graphQLDate;
        default:
          return customTypes.firstWhere((t) {
            return t.name == name;
          }, orElse: () {
            final message = 'Unknown type "$name".';
            if (typeName.span case final span?) {
              throw GraphQLRequestException.fromSourceSpan(message, span);
            }
            throw GraphQLRequestException.fromMessage(message);
          });
      }
    } else {
      throw GraphQLRequestException.fromSourceSpan(
          'Invalid type "${ctx.span.text}".', ctx.span);
    }
  }

  Future parseAndExecute(String text,
      {String? operationName,
      sourceUrl,
      Map<String, dynamic> variableValues = const {},
      initialValue,
      Map<String, dynamic> globalVariables = const {}}) {
    final operation = parseDocument(text, sourceUrl: sourceUrl);

    return executeDocument(operation,
        operationName: operationName,
        variableValues: variableValues,
        initialValue: initialValue,
        globalVariables: globalVariables);
  }

  DocumentContext parseDocument(
    String text, {
    sourceUrl,
  }) {
    final List<Token> tokens;
    try {
      tokens = scan(text, sourceUrl: sourceUrl);
    } on SyntaxError catch (e) {
      throw GraphQLRequestException([
        GraphQLExceptionError(e.message, locations: [
          if (e.span case final span?)
            GraphExceptionErrorLocation.fromSourceLocation(span.start),
        ]),
      ]);
    }
    var parser = Parser(tokens);
    var document = parser.parseDocument();

    if (parser.errors.isNotEmpty) {
      throw GraphQLRequestException(parser.errors
          .map((e) => GraphQLExceptionError(e.message, locations: [
                if (e.span case final span?)
                  GraphExceptionErrorLocation.fromSourceLocation(span.start),
              ]))
          .toList());
    }

    return document;
  }

  Future executeDocument(DocumentContext document,
      {Map<String, dynamic> variableValues = const <String, dynamic>{},
      initialValue,
      String? operationName,
      Map<String, dynamic> globalVariables = const <String, dynamic>{}}) async {
    final operation = getOperation(document, operationName);
    var coercedVariableValues =
        coerceVariableValues(_schema, operation, variableValues);

    if (rejectUnknownFields) {
      final rootType = operation.isQuery
          ? _schema.queryType
          : operation.isSubscription
              ? _schema.subscriptionType
              : _schema.mutationType;

      if (rootType != null) {
        _rejectUnknownFields(document, operation.selectionSet, rootType,
            coercedVariableValues, globalVariables, _newFieldVisits());
      }
    }

    if (operation.isQuery) {
      return await executeQuery(document, operation, _schema,
          coercedVariableValues, initialValue, globalVariables);
    } else if (operation.isSubscription) {
      return await subscribe(document, operation, _schema,
          coercedVariableValues, globalVariables, initialValue);
    } else {
      return executeMutation(document, operation, _schema,
          coercedVariableValues, initialValue, globalVariables);
    }
  }

  OperationDefinitionContext getOperation(
      DocumentContext document, String? operationName) {
    var ops = document.definitions.whereType<OperationDefinitionContext>();
    if (operationName == null) {
      return switch (ops.length) {
        1 => ops.first,
        0 => throw GraphQLRequestException.fromMessage(
            'This document does not define any operations.'),
        final count => throw GraphQLRequestException.fromMessage(
            'This document defines $count operations; send operationName '
            'to choose the one to run.'),
      };
    } else {
      return ops.firstWhere((d) => d.name == operationName,
          orElse: (() => throw GraphQLRequestException.fromMessage(
              'Missing required operation "$operationName".')));
    }
  }

  /// As variáveis de [operation]: o valor de [variableValues] conferido contra
  /// o tipo declarado e guardado como veio, ou o padrão da declaração; a
  /// variável `@jsonpath` guarda o [JsonPathArgument] que o resultado de um
  /// campo anterior preenche. Quem converte é o [coerceArgumentValues], uma
  /// vez só, como faz com o valor escrito no texto.
  Map<String, dynamic> coerceVariableValues(
      GraphQLSchema schema,
      OperationDefinitionContext operation,
      Map<String, dynamic> variableValues) {
    var coercedValues = <String, dynamic>{};
    var variableDefinitions =
        operation.variableDefinitions?.variableDefinitions ?? [];

    for (var variableDefinition in variableDefinitions) {
      var variableName = variableDefinition.variable.name;
      var variableType = variableDefinition.type;
      var defaultValue = variableDefinition.defaultValue;

      //if (variableName == null) {
      //  continue;
      //}
      var value = variableValues[variableName];
      dynamic toSet;

      final jp = getDirectiveValue(
          'jsonpath', 'path', variableDefinition, variableValues);

      if (value == null) {
        if (defaultValue != null) {
          toSet = defaultValue.value.computeValue(variableValues);
        } else if (!variableType.isNullable && jp == null) {
          throw GraphQLRequestException.fromSourceSpan(
              'Missing required variable "$variableName".',
              variableDefinition.span);
        }
      } else {
        var type = convertType(variableType);
        final ValidationResult validation;
        try {
          validation = type.validate(variableName, value);
        } on TypeError {
          throw GraphQLRequestException.fromSourceSpan(
              'Invalid value for variable "$variableName".',
              variableDefinition.span);
        }

        if (!validation.successful) {
          throw GraphQLRequestException(validation.errors
              .map((e) => GraphQLExceptionError(e, locations: [
                    GraphExceptionErrorLocation.fromSourceLocation(
                        variableDefinition.span.start)
                  ]))
              .toList());
        } else {
          toSet = value;
        }
      }

      if (jp != null) {
        toSet = JsonPathArgument(jp, variableDefinition, toSet, coercedValues);
      }

      coercedValues[variableName] = toSet;
    }

    return coercedValues;
  }

  /// Os caminhos das variáveis `@jsonpath` de [map], cada um terminado pelo
  /// [JsonPathArgument] que ele preenche. A diretiva fica na definição da
  /// variável, então o [JsonPathArgument] só aparece no primeiro nível de
  /// [map], nunca dentro do valor de uma variável.
  List<List> makeLazy(Map<String, dynamic> map) {
    final lazy = <List>[];

    for (final val in map.values) {
      if (val is JsonPathArgument) {
        lazy.add([...val.splitted, val]);
      }
    }

    return lazy;
  }

  Future<Map<String, dynamic>> executeQuery(
      DocumentContext document,
      OperationDefinitionContext query,
      GraphQLSchema schema,
      Map<String, dynamic> variableValues,
      initialValue,
      Map<String, dynamic> globalVariables) async {
    var queryType = schema.queryType;
    var selectionSet = query.selectionSet;

    return executeSelectionSet(document, selectionSet, queryType, initialValue,
        variableValues, globalVariables,
        lazy: makeLazy(variableValues));
  }

  Future<Map<String?, dynamic>> executeMutation(
      DocumentContext document,
      OperationDefinitionContext mutation,
      GraphQLSchema schema,
      Map<String, dynamic> variableValues,
      initialValue,
      Map<String, dynamic> globalVariables) async {
    var mutationType = schema.mutationType;

    if (mutationType == null) {
      throw GraphQLRequestException.fromMessage(
          'The schema does not define a mutation type.');
    }

    var selectionSet = mutation.selectionSet;
    return executeSelectionSet(document, selectionSet, mutationType,
        initialValue, variableValues, globalVariables,
        lazy: makeLazy(variableValues));
  }

  Future<Stream<Map<String, dynamic>>> subscribe(
      DocumentContext document,
      OperationDefinitionContext subscription,
      GraphQLSchema schema,
      Map<String, dynamic> variableValues,
      Map<String, dynamic> globalVariables,
      initialValue) async {
    var sourceStream = await createSourceEventStream(
        document, subscription, schema, variableValues, initialValue);
    return mapSourceToResponseEvent(sourceStream, subscription, schema,
        document, initialValue, variableValues, globalVariables);
  }

  Future<Stream> createSourceEventStream(
      DocumentContext document,
      OperationDefinitionContext subscription,
      GraphQLSchema schema,
      Map<String?, dynamic> variableValues,
      initialValue) {
    var selectionSet = subscription.selectionSet;
    var subscriptionType = schema.subscriptionType;
    if (subscriptionType == null) {
      throw GraphQLRequestException.fromSourceSpan(
          'The schema does not define a subscription type.',
          subscription.span!);
    }
    final objFields =
        collectFields(document, subscriptionType, selectionSet, variableValues);

    if (objFields.length != 1) {
      throw GraphQLRequestException.fromSourceSpan(
          'The grouped field set from this query must have exactly one entry.',
          selectionSet.span!);
    }

    var fields = objFields.values.first.item2;
    var fieldName = fields.first.field!.fieldName.alias?.name ??
        fields.first.field!.fieldName.name;
    var field = fields.first;
    var argumentValues =
        coerceArgumentValues(subscriptionType, field, variableValues);
    return resolveFieldEventStream(
        subscriptionType, initialValue, fieldName, argumentValues);
  }

  Stream<Map<String, dynamic>> mapSourceToResponseEvent(
    Stream sourceStream,
    OperationDefinitionContext subscription,
    GraphQLSchema schema,
    DocumentContext document,
    initialValue,
    Map<String, dynamic> variableValues,
    Map<String, dynamic> globalVariables,
  ) async* {
    await for (var event in sourceStream) {
      yield await executeSubscriptionEvent(document, subscription, schema,
          event, variableValues, globalVariables);
    }
  }

  Future<Map<String, dynamic>> executeSubscriptionEvent(
      DocumentContext document,
      OperationDefinitionContext subscription,
      GraphQLSchema schema,
      initialValue,
      Map<String, dynamic> variableValues,
      Map<String, dynamic> globalVariables) async {
    var selectionSet = subscription.selectionSet;
    var subscriptionType = schema.subscriptionType;
    if (subscriptionType == null) {
      throw GraphQLRequestException.fromSourceSpan(
          'The schema does not define a subscription type.',
          subscription.span!);
    }
    try {
      var data = await executeSelectionSet(document, selectionSet,
          subscriptionType, initialValue, variableValues, globalVariables,
          lazy: makeLazy(variableValues));
      return {'data': data};
    } on GraphQLException catch (e) {
      return {
        'data': null,
        'errors': [e.errors.map((e) => e.toJson()).toList()]
      };
    }
  }

  Future<Stream> resolveFieldEventStream(GraphQLObjectType subscriptionType,
      rootValue, String? fieldName, Map<String, dynamic> argumentValues) async {
    var field = subscriptionType.fields.firstWhere((f) => f.name == fieldName,
        orElse: () {
      throw GraphQLRequestException.fromMessage(
          'No subscription field named "$fieldName" is defined.');
    });
    var resolver = field.resolve!;
    final dynamic result;
    try {
      result = await resolver(rootValue, argumentValues);
    } on GraphQLRequestException catch (e, st) {
      Error.throwWithStackTrace(GraphQLException(e.errors), st);
    }
    if (result is Stream) {
      return result;
    } else {
      return Stream.fromIterable([result]);
    }
  }

  Future<Map<String, dynamic>> executeSelectionSet(
    DocumentContext document,
    SelectionSetContext selectionSet,
    GraphQLObjectType? objectType,
    objectValue,
    Map<String, dynamic> variableValues,
    Map<String, dynamic> globalVariables, {
    List<List> lazy = const [],
    GraphQLObjectType? parentType,
  }) async {
    var groupedFieldSet = collectFields(
        document, objectType!, selectionSet, variableValues,
        parents: [if (parentType != null) parentType]);

    var resultMap = <String, dynamic>{};

    for (var responseKey in groupedFieldSet.keys) {
      if (responseKey == null) {
        continue;
      }

      final nextLazy = <List>[];
      final doneLazy = <List>[];

      for (final l in lazy) {
        if (l.first == responseKey) {
          final key = l.elementAt(0);
          final arr = l..removeAt(0);

          if (l.length > 1) {
            nextLazy.add(arr);
          } else {
            doneLazy.add([key, ...arr]);
          }
        }
      }

      final objFields = groupedFieldSet[responseKey]!;

      final fields = objFields.item2;

      for (var field in fields) {
        var fieldName =
            field.field?.fieldName.alias?.name ?? field.field?.fieldName.name;
        dynamic futureResponseValue;

        if (fieldName == '__typename') {
          futureResponseValue = objectType.name;
        } else {
          late GraphQLObjectType subType;
          GraphQLType? fieldType;

          for (final type in objFields.item1) {
            fieldType =
                type.fields.firstWhereOrNull((f) => f.name == fieldName)?.type;

            if (fieldType != null) {
              subType = type;
              break;
            }
          }

          if (fieldType == null) {
            continue;
          }

          futureResponseValue = await executeField(
              document,
              fieldName,
              subType,
              objectValue,
              fields,
              fieldType,
              Map<String, dynamic>.from(globalVariables)
                ..addAll(variableValues),
              globalVariables,
              lazy: nextLazy.toList());
        }

        final val = futureResponseValue;

        if (val != null) {
          resultMap[responseKey] = val;
        }

        for (final lz in doneLazy) {
          if (lz.first as String == responseKey) {
            (lz.last as JsonPathArgument).complete(val);
          }
        }
      }
      //final map = resultMap[responseKey];
    }

    return resultMap;
  }

  Future executeField(
      DocumentContext document,
      String? fieldName,
      GraphQLObjectType objectType,
      dynamic objectValue,
      List<SelectionContext> fields,
      GraphQLType fieldType,
      Map<String, dynamic> variableValues,
      Map<String, dynamic> globalVariables,
      {List<List> lazy = const []}) async {
    var field = fields[0];
    var argumentValues =
        coerceArgumentValues(objectType, field, variableValues);
    var resolvedValue = await resolveFieldValue(
        objectType,
        objectValue,
        fieldName,
        Map<String, dynamic>.from(globalVariables)..addAll(argumentValues));
    return completeValue(document, fieldName, fieldType, fields, resolvedValue,
        variableValues, globalVariables,
        lazy: lazy);
  }

  Map<String, dynamic> coerceArgumentValues(GraphQLObjectType objectType,
      SelectionContext field, Map<String?, dynamic> variableValues) {
    var coercedValues = <String, dynamic>{};
    var argumentValues = field.field?.arguments;
    var fieldName =
        field.field?.fieldName.alias?.name ?? field.field?.fieldName.name;
    var desiredField = objectType.fields.firstWhere((f) => f.name == fieldName,
        orElse: (() => throw GraphQLRequestException.fromMessage(
            '${objectType.name} has no field named "$fieldName".')));
    var argumentDefinitions = desiredField.inputs;

    for (var argumentDefinition in argumentDefinitions) {
      var argumentName = argumentDefinition.name;
      var argumentType = argumentDefinition.type;
      var defaultValue = argumentDefinition.defaultValue;

      var argumentValue =
          argumentValues?.firstWhereOrNull((a) => a.name == argumentName);
      final valueContext = argumentValue?.value;

      if (valueContext != null) {
        if (_undeclaredVariable(valueContext, variableValues)
            case final missing?) {
          throw GraphQLRequestException.fromSourceSpan(
              'Unknown variable: "${missing.name}"', missing.span);
        }
      }

      final inputValue = valueContext == null ||
              valueContext is NullValueContext
          ? null
          : valueContext.computeValue(variableValues as Map<String, dynamic>);

      if (inputValue == null) {
        if (valueContext is NullValueContext &&
            argumentType is! GraphQLNonNullableType) {
          coercedValues[argumentName] = null;
        } else if (defaultValue != null || argumentDefinition.defaultsToNull) {
          coercedValues[argumentName] = defaultValue;
        } else if (argumentType is GraphQLNonNullableType) {
          throw GraphQLRequestException.fromMessage(
              'Missing value for argument "$argumentName" of field "$fieldName".');
        } else {
          continue;
        }
      } else {
        final valueStart = valueContext?.span?.start;
        final valueLocations = <GraphExceptionErrorLocation>[
          if (valueStart != null)
            GraphExceptionErrorLocation.fromSourceLocation(valueStart),
        ];

        if (argumentType case GraphQLNonNullableType type) {
          if (type.ofType case GraphQLObjectType type) {
            argumentType = GraphQLNonNullableType(
                type.findBetterType(argumentName, inputValue));
          }
        } else if (argumentType case GraphQLObjectType type) {
          argumentType = type.findBetterType(argumentName, inputValue);
        }

        final ValidationResult validation;
        try {
          validation = argumentType.validate(argumentName, inputValue);
        } on TypeError {
          throw GraphQLRequestException([
            GraphQLExceptionError(
              'Invalid value for argument "$argumentName" of field '
              '"$fieldName".',
              locations: valueLocations,
            ),
          ]);
        }

        if (!validation.successful) {
          throw GraphQLRequestException([
            GraphQLExceptionError(
              'Invalid value for argument "$argumentName" of field '
              '"$fieldName".',
              locations: valueLocations,
            ),
            for (var error in validation.errors)
              GraphQLExceptionError(error, locations: valueLocations),
          ]);
        }

        try {
          coercedValues[argumentName] = argumentType.deserialize(inputValue);
        } on TypeError catch (e) {
          throw GraphQLException(<GraphQLExceptionError>[
            GraphQLExceptionError(
              'Type coercion error for value of argument "$argumentName" of field "$fieldName". \n[$inputValue]',
              locations: valueLocations,
            ),
            GraphQLExceptionError(
              e.toString(),
              locations: valueLocations,
            ),
          ]);
        }
      }
    }

    return coercedValues;
  }

  /// A primeira variável que [value] usa, em qualquer nível (lista ou
  /// objeto), sem entrada em [variables]: a variável que o documento não
  /// declarou. Nula quando todas as variáveis usadas existem. A variável
  /// declarada sem valor tem entrada (com nulo) e não conta.
  VariableContext? _undeclaredVariable(
      InputValueContext value, Map<String?, dynamic> variables) {
    switch (value) {
      case VariableContext():
        return variables.containsKey(value.name) ? null : value;
      case ListValueContext():
        for (final item in value.values) {
          if (_undeclaredVariable(item, variables) case final missing?) {
            return missing;
          }
        }
      case ObjectValueContext():
        for (final field in value.fields) {
          if (_undeclaredVariable(field.value, variables) case final missing?) {
            return missing;
          }
        }
    }
    return null;
  }

  Future resolveFieldValue(GraphQLObjectType objectType, dynamic objectValue,
      String? fieldName, Map<String, dynamic> argumentValues) async {
    final field = objectType.fields.firstWhere((f) => f.name == fieldName);
    final fieldResolve = field.resolve;

    if (objectValue case Map objectValue) {
      return objectValue[fieldName];
    } else if (fieldResolve == null) {
      if (defaultFieldResolver != null) {
        try {
          return await defaultFieldResolver!(
              objectValue, fieldName, argumentValues);
        } on GraphQLRequestException catch (e, st) {
          // O resolvedor é código do servidor: o pedido inválido que sai
          // dele (um executor aninhado com documento montado pelo servidor)
          // é defeito, não culpa de quem chamou.
          Error.throwWithStackTrace(GraphQLException(e.errors), st);
        }
      }
      return null;
    } else {
      try {
        return await fieldResolve(objectValue, argumentValues);
      } on GraphQLRequestException catch (e, st) {
        Error.throwWithStackTrace(GraphQLException(e.errors), st);
      }
    }
  }

  Future completeValue(
      DocumentContext document,
      String? fieldName,
      GraphQLType fieldType,
      List<SelectionContext> fields,
      dynamic result,
      Map<String, dynamic> variableValues,
      Map<String, dynamic> globalVariables,
      {List<List> lazy = const []}) async {
    if (fieldType is GraphQLNonNullableType) {
      var innerType = fieldType.ofType;
      var completedResult = await completeValue(document, fieldName, innerType,
          fields, result, variableValues, globalVariables);

      if (completedResult == null) {
        throw GraphQLException.fromMessage(
            'Null value provided for non-nullable field "$fieldName".');
      } else {
        return completedResult;
      }
    }

    if (result == null) {
      return null;
    }

    if (fieldType is GraphQLListType) {
      if (result is! Iterable) {
        throw GraphQLException.fromMessage(
            'Value of field "$fieldName" must be a list or iterable, got $result instead.');
      }

      var innerType = fieldType.ofType;
      var futureOut = [];

      for (var resultItem in result) {
        futureOut.add(completeValue(document, '(item in "$fieldName")',
            innerType, fields, resultItem, variableValues, globalVariables));
      }

      var out = [];
      for (var f in futureOut) {
        out.add(await f);
      }

      return out;
    }

    if (fieldType is GraphQLScalarType) {
      try {
        final ret = fieldType.serialize(result);

        return ret;
      } on TypeError {
        throw GraphQLException.fromMessage(
            'Value of field "$fieldName" must be ${fieldType.valueType}, got $result (${result.runtimeType}) instead.');
      }
    }

    if (fieldType is GraphQLFixedType) {
      final ret = fieldType.serialize(result);

      return ret;
    }

    if (fieldType is GraphQLObjectType || fieldType is GraphQLUnionType) {
      GraphQLObjectType objectType;

      if (fieldType is GraphQLObjectType && !fieldType.isInterface) {
        objectType = fieldType;
      } else {
        objectType = resolveAbstractType(fieldName, fieldType, result);
      }

      var subSelectionSet = mergeSelectionSets(fields);

      if (subSelectionSet.selections.isEmpty) {
        throw GraphQLRequestException.fromMessage(
            'Field "$fieldName" of type "${objectType.name}" must have a selection of subfields.');
      }

      return await executeSelectionSet(document, subSelectionSet, objectType,
          result, variableValues, globalVariables,
          lazy: lazy, parentType: fieldType as GraphQLObjectType);
    }

    throw UnsupportedError('Unsupported type: $fieldType');
  }

  GraphQLObjectType resolveAbstractType(
      String? fieldName, GraphQLType type, dynamic result) {
    List<GraphQLObjectType> possibleTypes;

    if (type is GraphQLObjectType) {
      if (type.isInterface) {
        possibleTypes = type.possibleTypes;

        if (type.findTypeFromResult case final find?) {
          final found = find(result as Map<String, dynamic>);

          if (found != null) {
            return found;
          }
        }
      } else {
        return type;
      }
    } else if (type is GraphQLUnionType) {
      possibleTypes = type.possibleTypes;
    } else {
      throw ArgumentError();
    }

    if (result case {'__type': GraphQLObjectType type}) {
      return type;
    }

    final errors = <GraphQLExceptionError>[];
    final types = [];

    for (var t in possibleTypes) {
      try {
        //print('TRYING $t');
        var validation =
            t.validate(fieldName!, foldToStringDynamic(result as Map?));

        if (validation.successful) {
          types.add(t);
        } else {
          //print('errors ${validation.errors}');
          errors.addAll(validation.errors.map((m) => GraphQLExceptionError(m)));
        }
      } on GraphQLException catch (e) {
        //print('FOO $e');
        errors.addAll(e.errors);
      }
    }

    if (types.isNotEmpty) {
      if (types.length == 1) {
        return types.first;
      } else if (type is GraphQLObjectType) {
        return type;
      }
    }

    errors.insert(
        0,
        GraphQLExceptionError('Cannot convert value $result to type $type.\n'
            'RT: ${type.runtimeType}\n'
            'Types: ${types.length} $types\n'
            'PossibleTypes: $possibleTypes\n'
            'IsInterface: ${type is GraphQLObjectType && type.isInterface}\n'));

    throw GraphQLException(errors);
  }

  SelectionSetContext mergeSelectionSets(List<SelectionContext> fields) {
    var selections = <SelectionContext>[];

    for (var field in fields) {
      if (field.field?.selectionSet != null) {
        selections.addAll(field.field!.selectionSet!.selections);
      } else if (field.inlineFragment?.selectionSet != null) {
        selections.addAll(field.inlineFragment!.selectionSet.selections);
      }
    }

    return SelectionSetContext.merged(selections);
  }

  /// Percorre [selectionSet] sobre [objectType] pelo mesmo `collectFields` da
  /// execução e lança [GraphQLRequestException] no primeiro campo que o tipo
  /// em foco não declara: `Cannot query field "<campo>" on type "<tipo>".`.
  /// O tipo em foco é [objectType] para o campo selecionado direto e o tipo
  /// da condição para o campo de dentro de um fragmento `... on X`. Desce na
  /// seleção de cada campo cujo tipo, sem não-nulo e sem lista, é objeto ou
  /// interface, no próprio tipo, também quando ele tem tipos possíveis; na
  /// união, que não tem campos próprios, desce em cada tipo possível.
  ///
  /// [variableValues] são as variáveis que o `collectFields` deste nível lê
  /// (no nível raiz, só as da operação, como em [executeSelectionSet]); os
  /// níveis de baixo leem [globalVariables] somadas a elas, como o
  /// [executeField] repassa. [visited] guarda cada descida já feita (tipo,
  /// tipo pai e grupo de campos), para o fragmento que se inclui a si mesmo
  /// e a seleção repetida não percorrerem o mesmo trecho de novo.
  /// [parentType] é o tipo do campo de onde se desceu, que o `collectFields`
  /// usa para aplicar os fragmentos.
  void _rejectUnknownFields(
      DocumentContext document,
      SelectionSetContext selectionSet,
      GraphQLObjectType objectType,
      Map<String, dynamic> variableValues,
      Map<String, dynamic> globalVariables,
      Set<_FieldVisit> visited,
      {GraphQLObjectType? parentType}) {
    final groupedFieldSet = collectFields(
        document, objectType, selectionSet, variableValues,
        parents: [if (parentType != null) parentType]);
    final fieldVariableValues = Map<String, dynamic>.from(globalVariables)
      ..addAll(variableValues);

    for (final responseKey in groupedFieldSet.keys) {
      if (responseKey == null) {
        continue;
      }

      final objFields = groupedFieldSet[responseKey]!;
      final fields = objFields.item2;

      for (final field in fields) {
        final fieldName =
            field.field?.fieldName.alias?.name ?? field.field?.fieldName.name;

        if (fieldName == '__typename') {
          continue;
        }

        GraphQLType? fieldType;

        for (final type in objFields.item1) {
          fieldType =
              type.fields.firstWhereOrNull((f) => f.name == fieldName)?.type;

          if (fieldType != null) {
            break;
          }
        }

        if (fieldType == null) {
          final owner = objFields.item1.contains(objectType)
              ? objectType
              : objFields.item1.first;
          final message =
              'Cannot query field "$fieldName" on type "${owner.name}".';

          if (field.field?.fieldName.span case final span?) {
            throw GraphQLRequestException.fromSourceSpan(message, span);
          }
          throw GraphQLRequestException.fromMessage(message);
        }

        var namedType = fieldType;

        while (true) {
          if (namedType is GraphQLNonNullableType) {
            namedType = namedType.ofType;
          } else if (namedType is GraphQLListType) {
            namedType = namedType.ofType;
          } else {
            break;
          }
        }

        final (focusTypes, childParent) = switch (namedType) {
          GraphQLObjectType() => (<GraphQLObjectType>[namedType], namedType),
          GraphQLUnionType(:final possibleTypes) => (possibleTypes, null),
          _ => (const <GraphQLObjectType>[], null),
        };

        if (focusTypes.isEmpty) {
          continue;
        }

        final subSelectionSet = mergeSelectionSets(fields);

        if (subSelectionSet.selections.isEmpty) {
          continue;
        }

        for (final focusType in focusTypes) {
          if (!visited.add((focusType, childParent, fields))) {
            continue;
          }

          _rejectUnknownFields(document, subSelectionSet, focusType,
              fieldVariableValues, globalVariables, visited,
              parentType: childParent);
        }
      }
    }
  }

  /// Um conjunto vazio de descidas para [_rejectUnknownFields], que compara
  /// os tipos e cada campo do grupo pela identidade.
  Set<_FieldVisit> _newFieldVisits() {
    const fieldsEquality =
        ListEquality<SelectionContext>(IdentityEquality<SelectionContext>());

    return HashSet<_FieldVisit>(
      equals: (a, b) =>
          identical(a.$1, b.$1) &&
          identical(a.$2, b.$2) &&
          fieldsEquality.equals(a.$3, b.$3),
      hashCode: (visit) => Object.hash(identityHashCode(visit.$1),
          identityHashCode(visit.$2), fieldsEquality.hash(visit.$3)),
    );
  }

  Map<String?, Tuple2<Set<GraphQLObjectType>, List<SelectionContext>>>
      collectFields(
          DocumentContext document,
          GraphQLObjectType objectType,
          SelectionSetContext selectionSet,
          Map<String?, dynamic> variableValues,
          {List? visitedFragments,
          Iterable<GraphQLObjectType> parents = const []}) {
    final groupedFields =
        <String?, Tuple2<Set<GraphQLObjectType>, List<SelectionContext>>>{};
    visitedFragments ??= [];

    for (var selection in selectionSet.selections) {
      final field = selection.field;

      if (field != null) {
        if (getDirectiveValue('skip', 'if', field, variableValues) == true) {
          continue;
        }
        if (getDirectiveValue('include', 'if', field, variableValues) ==
            false) {
          continue;
        }

        var responseKey = selection.field!.fieldName.alias?.alias ??
            selection.field!.fieldName.name;
        var groupForResponseKey = groupedFields.putIfAbsent(
            responseKey, () => Tuple2({objectType}, []));
        groupForResponseKey.item2.add(selection);
      } else if (selection.fragmentSpread != null) {
        var fragmentSpreadName = selection.fragmentSpread!.name;

        if (visitedFragments.contains(fragmentSpreadName)) continue;

        visitedFragments.add(fragmentSpreadName);

        var fragment = document.definitions
            .whereType<FragmentDefinitionContext>()
            .firstWhereOrNull((f) => f.name == fragmentSpreadName);

        if (fragment == null) continue;
        var fragmentType = fragment.typeCondition;
        final subType = doesFragmentTypeApply(objectType, fragmentType,
            parents: parents.isEmpty ? [objectType] : parents);
        if (subType == null) continue;
        var fragmentSelectionSet = fragment.selectionSet;
        var fragmentGroupFieldSet = collectFields(
            document, subType, fragmentSelectionSet, variableValues,
            parents: [
              ...(parents.isEmpty ? [objectType] : parents),
              subType
            ]);

        for (var responseKey in fragmentGroupFieldSet.keys) {
          var fragmentGroup = fragmentGroupFieldSet[responseKey]!;
          var groupForResponseKey =
              (groupedFields[responseKey] ??= Tuple2({}, []));

          groupForResponseKey.item1.addAll([subType, ...fragmentGroup.item1]);
          fragmentGroup.item2.forEach(groupForResponseKey.item2.add);
        }
      } else if (selection.inlineFragment != null) {
        var fragmentType = selection.inlineFragment!.typeCondition;
        final subType = doesFragmentTypeApply(objectType, fragmentType,
            parents: parents.isEmpty ? [objectType] : parents);

        if (subType == null) continue;

        var fragmentSelectionSet = selection.inlineFragment!.selectionSet;
        var fragmentGroupFieldSet = collectFields(
            document, subType, fragmentSelectionSet, variableValues,
            parents: [
              ...(parents.isEmpty ? [objectType] : parents),
              subType
            ]);

        for (var responseKey in fragmentGroupFieldSet.keys) {
          var fragmentGroup = fragmentGroupFieldSet[responseKey]!;
          var groupForResponseKey =
              (groupedFields[responseKey] ??= Tuple2({}, []));

          groupForResponseKey.item1.addAll([subType, ...fragmentGroup.item1]);
          fragmentGroup.item2.forEach(groupForResponseKey.item2.add);
        }
      }
    }

    return groupedFields;
  }

  dynamic getDirectiveValue(String name, String argumentName, Directives holder,
      Map<String?, dynamic> variableValues) {
    var directive = holder.directives.firstWhereOrNull((d) {
      var vv = d.value;

      if (vv is VariableContext) {
        return vv.name == name;
      } else if (vv == null) {
        return d.nameToken?.text == name;
      } else {
        return vv.computeValue(variableValues as Map<String, dynamic>) == name;
      }
    });

    if (directive == null) return null;
    if (directive.argument?.name != argumentName) return null;

    var vv = directive.argument!.value;
    if (vv is VariableContext) {
      var vname = vv.name;
      if (!variableValues.containsKey(vname)) {
        throw GraphQLRequestException.fromSourceSpan(
            'Unknown variable: "$vname"', vv.span);
      }
      return variableValues[vname];
    }
    return vv.computeValue(variableValues as Map<String, dynamic>);
  }

  GraphQLObjectType? doesFragmentTypeApply(
      GraphQLObjectType? objectType, TypeConditionContext fragmentType,
      {Iterable<GraphQLObjectType> parents = const []}) {
    var type = convertType(TypeContext(fragmentType.typeName, null),
        usePolymorphicName: true, parents: parents);

    if (type is! GraphQLObjectType ||
        (type.isInterface &&
            _collectTypes.isImplementationOf(type, objectType!)) ||
        (type is GraphQLUnionType &&
            type.possibleTypes.any(
                (t) => _collectTypes.isImplementationOf(t, objectType!)))) {
      return null;
    }

    return type;
  }
}
