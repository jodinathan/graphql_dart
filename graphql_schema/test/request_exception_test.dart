import 'package:graphql_schema2/graphql_schema2.dart';
import 'package:source_span/source_span.dart';
import 'package:test/test.dart';

void main() {
  test('fromMessage builds one error without locations', () {
    final e = GraphQLRequestException.fromMessage('Unknown type "Nope".');

    expect(e, isA<GraphQLException>());
    expect(e, isA<GraphQLRequestException>());
    expect(e.errors, hasLength(1));
    expect(e.errors.single.message, 'Unknown type "Nope".');
    expect(e.errors.single.locations, isEmpty);
    expect(e.toJson(), {
      'errors': [
        {'message': 'Unknown type "Nope".'},
      ],
    });
  });

  test('fromSourceSpan builds one error at the start of the span', () {
    final span = SourceFile.fromString('{ ping }\n{ gym }').span(11, 14);
    final e = GraphQLRequestException.fromSourceSpan(
        'Field "gym" of type "Gym" must have a selection of subfields.', span);

    expect(e, isA<GraphQLException>());
    expect(e, isA<GraphQLRequestException>());
    expect(e.errors.single.locations.single.line, 1);
    expect(e.errors.single.locations.single.column, 2);
    expect(e.toJson(), {
      'errors': [
        {
          'message':
              'Field "gym" of type "Gym" must have a selection of subfields.',
          'locations': [
            {'line': 1, 'column': 2},
          ],
        },
      ],
    });
  });

  test('the constructor keeps every error, like GraphQLException', () {
    final errors = [
      GraphQLExceptionError('one'),
      GraphQLExceptionError('two',
          locations: [GraphExceptionErrorLocation(3, 4)]),
    ];
    final request = GraphQLRequestException(errors);

    expect(request.errors, errors);
    expect(request.toJson(), GraphQLException(errors).toJson());
  });
}
