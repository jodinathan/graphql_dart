import 'package:graphql_schema2/graphql_schema2.dart';
import 'package:graphql_server2/graphql_server2.dart';
import 'package:test/test.dart';

/// Cada origem de pedido inválido do executor lança [GraphQLRequestException]:
/// o documento, a operação, as variáveis ou os argumentos não servem ao
/// esquema.
void main() {
  var innerInput = inputObjectType('InnerInput',
      inputFields: [inputField('text', graphQLString.nonNullable())]);

  var probeInput = inputObjectType('ProbeInput', inputFields: [
    inputField('text', graphQLString),
    inputField('inner', innerInput),
  ]);

  var other = GraphQL(graphQLSchema(
    queryType: GraphQLDynamicObjectType('OtherQuery', fields: [
      GraphQLObjectField('ping', graphQLString, resolve: (_, __) => 'pong'),
    ]),
  ));

  Map<String, dynamic>? nArgs;

  var schema = graphQLSchema(
    queryType: GraphQLDynamicObjectType('Query', fields: [
      GraphQLObjectField('ping', graphQLString, resolve: (_, __) => 'pong'),
      GraphQLObjectField(
        'who',
        GraphQLDynamicObjectType('Who',
            fields: [GraphQLObjectField('name', graphQLString)]),
        resolve: (_, __) => {'name': 'Ana'},
      ),
      GraphQLObjectField(
        'echo',
        graphQLString,
        inputs: [GraphQLFieldInput('probe', probeInput.nonNullable())],
        resolve: (_, args) {
          var probe = args['probe'] as Map<String, dynamic>;
          var inner = probe['inner'] as Map<String, dynamic>?;
          return inner?['text'] ?? probe['text'];
        },
      ),
      GraphQLObjectField(
        'n',
        graphQLInt,
        inputs: [GraphQLFieldInput('v', graphQLInt)],
        resolve: (_, args) {
          nArgs = args;
          return args['v'] as int?;
        },
      ),
      GraphQLObjectField(
        'l',
        graphQLInt,
        inputs: [GraphQLFieldInput('v', GraphQLListType(graphQLInt))],
        resolve: (_, args) => (args['v'] as List?)?.length,
      ),
      GraphQLObjectField(
        'inner',
        graphQLString,
        resolve: (_, __) => other.parseAndExecute('{ ping ~ }'),
      ),
    ]),
    directiveTypes: [
      GraphQLDirectiveType('jsonpath',
          inputFields: [inputField('path', graphQLString.nonNullable())],
          locations: {DirectiveLocation.variableDefinition}),
    ],
  );

  var graphQL = GraphQL(schema);

  final isRequestError = throwsA(isA<GraphQLRequestException>());

  Future run(String text, [Map<String, dynamic> variables = const {}]) async =>
      await graphQL.parseAndExecute(text, variableValues: variables);

  test('a character the lexer does not know', () {
    expect(() => graphQL.parseDocument('{ ping ~ }'), isRequestError);
  });

  test('a parser error', () {
    expect(() => graphQL.parseDocument('mutation {'), isRequestError);
  });

  test('a document without operations', () {
    expect(
        () => graphQL.getOperation(
            graphQL.parseDocument('fragment F on Query { ping }'), null),
        isRequestError);
  });

  test('several operations without operationName', () {
    expect(
        () => graphQL.getOperation(
            graphQL.parseDocument('query A { ping } query B { ping }'), null),
        isRequestError);
  });

  test('the requested operation does not exist', () {
    expect(() => graphQL.getOperation(graphQL.parseDocument('{ ping }'), 'C'),
        isRequestError);
  });

  group('variables', () {
    const text = r'query ($p: ProbeInput!) { echo(probe: $p) }';

    test('a required variable without value', () {
      expect(run(text), isRequestError);
    });

    test('a variable that fails validation', () {
      expect(
          run(text, {
            'p': {'inner': <String, dynamic>{}}
          }),
          isRequestError);
    });

    test('a variable with the wrong shape (TypeError in validate)', () {
      expect(run(text, {'p': 'texto'}), isRequestError);
    });

    test('an unknown declared type', () {
      expect(run(r'query ($x: Nope) { ping }', {'x': 1}), isRequestError);
    });
  });

  test('a mutation on a schema without mutations', () {
    expect(run('mutation { ping }'), isRequestError);
  });

  test('a subscription on a schema without subscriptions', () {
    expect(run('subscription { ping }'), isRequestError);
  });

  test('an unknown field sharing the response key', () {
    expect(run('{ a: nope a: ping }'), isRequestError);
  });

  group('arguments', () {
    test('a required argument without value', () {
      expect(run('{ echo }'), isRequestError);
    });

    test('an argument that fails validation', () async {
      try {
        await run('{ echo(probe: {inner: {}}) }');
        fail('the document should be refused');
      } on GraphQLRequestException catch (e) {
        expect(e.errors.first.message,
            'Invalid value for argument "probe" of field "echo".');
        expect(e.errors.first.locations, isNotEmpty);
        expect(e.errors.map((e) => e.message),
            everyElement(isNot(contains('Are you selecting'))));
      }
    });

    test('an object argument with the wrong shape (TypeError in validate)', () {
      expect(run('{ echo(probe: "x") }'), isRequestError);
    });

    test('a list argument with the wrong shape (TypeError in validate)', () {
      expect(run('{ l(v: "x") }'), isRequestError);
    });

    test('an undeclared variable', () {
      expect(run(r'{ n(v: $zz) }'), isRequestError);
    });

    test('an undeclared variable inside a list or an object', () {
      expect(run(r'{ l(v: [1, $zz]) }'), isRequestError);
      expect(run(r'{ echo(probe: {inner: {text: $zz}}) }'), isRequestError);
    });

    test('a declared nullable variable without value is a null argument',
        () async {
      nArgs = null;
      final result = await run(r'query ($x: Int) { n(v: $x) }');

      expect(result, <String, dynamic>{});
      expect(nArgs, isNotNull);
      expect(nArgs!['v'], isNull);
    });

    test('a literal null argument reaches the resolver as a null key',
        () async {
      nArgs = null;
      await run('{ n(v: null) }');

      expect(nArgs, isNotNull);
      expect(nArgs!.containsKey('v'), isTrue);
      expect(nArgs!['v'], isNull);
    });

    test('an absent argument does not reach the resolver', () async {
      nArgs = null;
      await run('{ n }');

      expect(nArgs, isNotNull);
      expect(nArgs!.containsKey('v'), isFalse);
    });

    test('a literal value argument reaches the resolver', () async {
      nArgs = null;
      await run('{ n(v: 3) }');

      expect(nArgs!['v'], 3);
    });
  });

  test('an object field without a selection of subfields', () {
    expect(run('{ who }'), isRequestError);
  });

  test('an unknown variable in a directive', () {
    expect(run(r'{ ping @skip(if: $nope) }'), isRequestError);
  });

  test('a json path that does not start with \$.', () {
    expect(run(r'query ($id: Int @jsonpath(path: "rows")) { ping }'),
        isRequestError);
  });

  test('a request error raised by a resolver is a server defect', () {
    expect(
        run('{ inner }'),
        throwsA(allOf(
            isA<GraphQLException>(), isNot(isA<GraphQLRequestException>()))));
  });

  test('__type of an unknown type is null, not an error', () async {
    expect(await run('{ __type(name: "Nope") { name } }'), <String, dynamic>{});
  });
}
