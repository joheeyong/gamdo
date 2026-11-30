import 'package:flutter_test/flutter_test.dart';
import 'package:gamdo/core/network/api_client.dart';

void main() {
  test('주소에 실린 인스타 토큰을 가린다', () {
    expect(
      redactTokens('uri: https://graph.instagram.com/me?fields=user_id,username&access_token=IGQabc123'),
      'uri: https://graph.instagram.com/me?fields=user_id,username&access_token=***',
    );
  });

  test('여러 토큰과 대소문자를 모두 가리고 나머지는 그대로 둔다', () {
    expect(
      redactTokens('a?Access_Token=x1&code=y2&page=3 token=z9'),
      'a?Access_Token=***&code=***&page=3 token=***',
    );
  });
}
