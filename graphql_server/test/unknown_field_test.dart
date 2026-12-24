import 'package:graphql_schema2/graphql_schema2.dart';
import 'package:graphql_server2/graphql_server2.dart';
import 'package:test/test.dart';

/// O campo que o tipo não tem: some da resposta sem erro com
/// [GraphQL.rejectUnknownFields] desligado, e recusa o documento inteiro,
/// antes de qualquer resolvedor, com ele ligado.
void main() {
  var probeInput = inputObjectType('ProbeInput', inputFields: [
    inputField('text', graphQLString),
  ]);

  var who = GraphQLDynamicObjectType('Who',
      fields: [GraphQLObjectField('name', graphQLString)]);
  who.fields.add(GraphQLObjectField('friend', who));

  var dog = GraphQLDynamicObjectType('Dog', fields: [
    GraphQLObjectField('name', graphQLString),
    GraphQLObjectField('barks', graphQLBoolean),
  ]);
  var cat = GraphQLDynamicObjectType('Cat', fields: [
    GraphQLObjectField('name', graphQLString),
    GraphQLObjectField('meows', graphQLBoolean),
  ]);
  var pet = GraphQLDynamicObjectType('Pet',
      fields: [GraphQLObjectField('name', graphQLString)],
      isInterface: true,
      possibleTypes: [dog, cat],
      findTypeFromResult: (result) => result.containsKey('barks') ? dog : cat);

  var chief = GraphQLDynamicObjectType('MemberChief', fields: [
    GraphQLObjectField('id', graphQLInt),
    GraphQLObjectField('themes', GraphQLListType(graphQLString)),
  ]);
  var mate = GraphQLDynamicObjectType('MemberMate', fields: [
    GraphQLObjectField('id', graphQLInt),
    GraphQLObjectField('email', graphQLString),
  ]);
  var member = GraphQLDynamicObjectType('Member', fields: [
    GraphQLObjectField('id', graphQLInt),
    GraphQLObjectField('themes', GraphQLListType(graphQLString)),
    GraphQLObjectField('email', graphQLString),
  ], possibleTypes: [
    chief,
    mate
  ]);

  var bumps = 0;
  var ghostCalls = 0;

  var schema = graphQLSchema(
    queryType: GraphQLDynamicObjectType('Query', fields: [
      GraphQLObjectField('ping', graphQLString, resolve: (_, __) => 'pong'),
      GraphQLObjectField('who', who, resolve: (_, __) => {'name': 'Ana'}),
      GraphQLObjectField(
        'echo',
        graphQLString,
        inputs: [GraphQLFieldInput('probe', probeInput.nonNullable())],
        resolve: (_, args) =>
            (args['probe'] as Map<String, dynamic>)['text'] as String?,
      ),
      GraphQLObjectField('must', who.nonNullable(),
          resolve: (_, __) => {'name': 'Bia'}),
      GraphQLObjectField('crew', GraphQLListType(who.nonNullable()),
          resolve: (_, __) => [
                {'name': 'Caio'}
              ]),
      GraphQLObjectField('ghost', who, resolve: (_, __) {
        ghostCalls++;
        return null;
      }),
      GraphQLObjectField('pet', pet,
          resolve: (_, __) => {'name': 'Rex', 'barks': true}),
      GraphQLObjectField('member', member,
          resolve: (_, __) => {'id': 1, 'email': 'a@b.c'}),
    ]),
    mutationType: GraphQLDynamicObjectType('Mutation', fields: [
      GraphQLObjectField('bump', who, resolve: (_, __) {
        bumps++;
        return {'name': 'bumped'};
      }),
    ]),
    subscriptionType: GraphQLDynamicObjectType('Subscription', fields: [
      GraphQLObjectField('tick', who,
          resolve: (_, __) => Stream.value({'name': 'tick'})),
    ]),
  );

  var lenient = GraphQL(schema);
  var strict = GraphQL(schema, rejectUnknownFields: true);
  var strictWithoutIntrospection =
      GraphQL(schema, introspect: false, rejectUnknownFields: true);

  setUp(() {
    bumps = 0;
    ghostCalls = 0;
  });

  Matcher refusal(String message) => throwsA(isA<GraphQLRequestException>()
      .having((e) => e.errors.first.message, 'message', message));

  test('the option is off by default', () {
    expect(lenient.rejectUnknownFields, isFalse);
    expect(strict.rejectUnknownFields, isTrue);
  });

  group('off', () {
    test('an unknown field disappears from the answer', () async {
      expect(await lenient.parseAndExecute('{ nope ping }'), {'ping': 'pong'});
    });

    test('an unknown field under a mutation still lets the resolver run',
        () async {
      expect(await lenient.parseAndExecute('mutation { bump { name nope } }'), {
        'bump': {'name': 'bumped'}
      });
      expect(bumps, 1);
    });
  });

  group('on', () {
    test('an unknown field on the root type', () {
      expect(() => strict.parseAndExecute('{ nope }'),
          refusal('Cannot query field "nope" on type "Query".'));
    });

    test('the refusal points at the field in the document', () async {
      try {
        await strict.parseAndExecute('{ ping nope }');
        fail('the document should be refused');
      } on GraphQLRequestException catch (e) {
        expect(e.errors.first.locations, isNotEmpty);
      }
    });

    test('an unknown field under an object field', () {
      expect(() => strict.parseAndExecute('{ who { nope } }'),
          refusal('Cannot query field "nope" on type "Who".'));
    });

    test('an unknown field under a non-null and a list field', () {
      expect(() => strict.parseAndExecute('{ must { nope } }'),
          refusal('Cannot query field "nope" on type "Who".'));
      expect(() => strict.parseAndExecute('{ crew { name nope } }'),
          refusal('Cannot query field "nope" on type "Who".'));
    });

    test('a mutation is refused before its resolver runs', () async {
      await expectLater(
          () => strict.parseAndExecute('mutation { bump { name nope } }'),
          refusal('Cannot query field "nope" on type "Who".'));
      expect(bumps, 0);
    });

    test('a known mutation runs', () async {
      expect(await strict.parseAndExecute('mutation { bump { name } }'), {
        'bump': {'name': 'bumped'}
      });
      expect(bumps, 1);
    });

    test('a later key never resolves when an earlier one is unknown', () async {
      await expectLater(() => strict.parseAndExecute('{ ghost { name } nope }'),
          refusal('Cannot query field "nope" on type "Query".'));
      expect(ghostCalls, 0);
    });

    test('an object whose resolver returns null is refused the same way',
        () async {
      await expectLater(() => strict.parseAndExecute('{ ghost { nope } }'),
          refusal('Cannot query field "nope" on type "Who".'));
      expect(ghostCalls, 0);
    });

    test('__typename and an alias answer normally', () async {
      expect(await strict.parseAndExecute('{ __typename ping }'),
          {'__typename': 'Query', 'ping': 'pong'});
      expect(await strict.parseAndExecute('{ a: ping }'), {'a': 'pong'});
    });

    test('an alias of an unknown field is refused by the real name', () {
      expect(() => strict.parseAndExecute('{ a: nope }'),
          refusal('Cannot query field "nope" on type "Query".'));
    });

    test('a field taken out by @skip or @include is not refused', () async {
      expect(await strict.parseAndExecute('{ ping nope @skip(if: true) }'),
          {'ping': 'pong'});
      expect(
          await strict.parseAndExecute(
              r'query ($on: Boolean) { ping nope @include(if: $on) }',
              variableValues: {'on': false}),
          {'ping': 'pong'});
    });

    test('a field inside a fragment', () async {
      expect(
          await strict
              .parseAndExecute('{ who { ...F } } fragment F on Who { name }'),
          {
            'who': {'name': 'Ana'}
          });
      expect(
          () => strict
              .parseAndExecute('{ who { ...F } } fragment F on Who { nope }'),
          refusal('Cannot query field "nope" on type "Who".'));
    });

    test('a fragment that includes itself ends', () async {
      expect(
          await strict.parseAndExecute(
              '{ who { ...F } } fragment F on Who { name friend { ...F } }'),
          {
            'who': {'name': 'Ana'}
          });
      expect(
          () => strict.parseAndExecute(
              '{ who { ...F } } fragment F on Who { nope friend { ...F } }'),
          refusal('Cannot query field "nope" on type "Who".'));
    });

    test('an interface is checked on itself, a fragment on its condition',
        () async {
      expect(
          await strict.parseAndExecute('{ pet { name ... on Dog { barks } } }'),
          {
            'pet': {'name': 'Rex', 'barks': true}
          });
      expect(() => strict.parseAndExecute('{ pet { barks } }'),
          refusal('Cannot query field "barks" on type "Pet".'));
      expect(() => strict.parseAndExecute('{ pet { ... on Dog { meows } } }'),
          refusal('Cannot query field "meows" on type "Dog".'));
    });

    group('an object with possible types', () {
      test('a field the base type declares passes without a fragment',
          () async {
        expect(await strict.parseAndExecute('{ member { id themes email } }'), {
          'member': {'id': 1, 'email': 'a@b.c'}
        });
      });

      test('a field no type declares is refused on the base type', () {
        expect(() => strict.parseAndExecute('{ member { nope } }'),
            refusal('Cannot query field "nope" on type "Member".'));
      });

      test('a fragment on a subtype with its own field passes', () async {
        expect(
            await strict.parseAndExecute(
                '{ member { id ... on MemberMate { email } } }'),
            {
              'member': {'id': 1, 'email': 'a@b.c'}
            });
      });

      test('a fragment on a subtype with a field it lacks is refused there',
          () {
        expect(
            () => strict
                .parseAndExecute('{ member { ... on MemberMate { themes } } }'),
            refusal('Cannot query field "themes" on type "MemberMate".'));
      });
    });

    test('a subscription is checked on the subscription root type', () {
      expect(() => strict.parseAndExecute('subscription { tick { nope } }'),
          refusal('Cannot query field "nope" on type "Who".'));
    });

    test('introspection answers when the schema has it', () async {
      final result =
          await strict.parseAndExecute('{ __schema { types { name } } }')
              as Map<String, dynamic>;
      expect(result['__schema'], isNotNull);
      expect(() => strict.parseAndExecute('{ __schema { nope } }'),
          refusal('Cannot query field "nope" on type "__Schema".'));
    });

    test('introspection is refused when the schema does not have it', () {
      expect(
          () => strictWithoutIntrospection
              .parseAndExecute('{ __schema { types { name } } }'),
          refusal('Cannot query field "__schema" on type "Query".'));
    });
  });
}
