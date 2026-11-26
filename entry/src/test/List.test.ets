import localUnitTest from './LocalUnit.test';
import contextPolicyTest from './ContextPolicy.test';
import summaryServiceTest from './SummaryService.test';

export default function testsuite() {
  localUnitTest();
  contextPolicyTest();
  summaryServiceTest();
}
