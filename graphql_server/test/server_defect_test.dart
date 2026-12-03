import 'package:graphql_schema2/graphql_schema2.dart';
import 'package:graphql_server2/graphql_server2.dart';
import 'package:test/test.dart';

/// Um resolvedor que devolve valor fora do tipo declarado é defeito do
/// servidor: o executor lança [GraphQLException], nunca
/// [GraphQLRequestException].
void main() {
  var cat = GraphQLDynamicObjectType('Cat',
      fields: [GraphQLObjectField('meow', graphQLString.nonNullable())]);
  var dog = GraphQLDynamicObjectType('Dog',
      fields: [GraphQLObjectField('bark', graphQLString.nonNullable())]);

  var schema = graphQLSchema(
    queryType: GraphQLDynamicObjectType('Query', fields: [
      GraphQLObjectField('must', graphQLString.nonNullable(),
          resolve: (_, __) => null),
      GraphQLObjectField('many', GraphQLListType(graphQLString),
          resolve: (_, __) => 'um texto'),
      GraphQLObjectField('count', graphQLInt, resolve: (_, __) => 'três'),
      GraphQLObjectField('pet', GraphQLUnionType('Pet', [cat, dog]),
          resolve: (_, __) => {'nada': 1}),
    ]),
  );

  var graphQL = GraphQL(schema);

  final isDefect = throwsA(
      allOf(isA<GraphQLException>(), isNot(isA<GraphQLRequestException>())));

  Future run(String text) async => await graphQL.parseAndExecute(text);

  test('null for a non-nullable field', () {
    expect(run('{ must }'), isDefect);
  });

  test('a value that is not a list for a list field', () {
    expect(run('{ many }'), isDefect);
  });

  test('a scalar that serialize refuses', () {
    expect(run('{ count }'), isDefect);
  });

  test('a value that matches no possible type of a union', () {
    expect(
        run('{ pet { ... on Cat { meow } ... on Dog { bark } } }'), isDefect);
  });
}
