import type { ReactNode } from "react";
import { Layout } from "../components/Layout";

// The canonical privacy policy and terms for Change Fabric and every project it
// publishes. Anyone running their own copy of moose may link to these pages, so
// the text must stay true for a deployment we have never seen. Change what a
// project collects or keeps, and change this page in the same release.

const EFFECTIVE = { iso: "2026-12-30", label: "December 30, 2026" };
const ISSUES_URL = "https://github.com/change-fabric/change-fabric/issues";
const GOOGLE_POLICY_URL = "https://developers.google.com/terms/api-services-user-data-policy";

function LegalPage({ title, lede, children }: { title: string; lede: string; children: ReactNode }) {
  return (
    <Layout>
      <article className="legal">
        <header className="page-head">
          <p className="eyebrow">
            Effective <time dateTime={EFFECTIVE.iso}>{EFFECTIVE.label}</time>
          </p>
          <h1>{title}</h1>
          <p className="section-lede">{lede}</p>
        </header>
        <div className="spec-body">{children}</div>
      </article>
    </Layout>
  );
}

function Contact() {
  return (
    <p>
      Open an issue at <a href={ISSUES_URL}>github.com/change-fabric/change-fabric</a>. Issues are
      public, so do not include personal or confidential details.
    </p>
  );
}

export function Privacy() {
  return (
    <LegalPage
      title="Privacy policy"
      lede="This policy covers changefabric.org and the open source projects Change Fabric publishes, including moose."
    >
      <h2>The short version</h2>
      <ul>
        <li>Change Fabric publishes software that you run yourself. We do not sell data or show ads.</li>
        <li>
          A copy of moose keeps its data in the accounts and machines of whoever runs it. It sends
          none of it to Change Fabric.
        </li>
        <li>This website has no analytics and sets no cookies.</li>
      </ul>

      <h2>Who is responsible for your data</h2>
      <p>
        Change Fabric is responsible for this website and for anything sent to a service we run.
        Each copy of moose is run by an operator: the person or organization that installed it. The
        operator, not Change Fabric, controls the data in that copy and answers requests about it.
        An operator may link to this policy to describe an unmodified copy of moose. The link does not
        replace their own duties: they must still tell their users who they are, how to reach them,
        where the copy is hosted, and anything they changed, added or set differently.
      </p>

      <h2>This website</h2>
      <p>
        The site stores your light or dark theme choice in your browser. It is hosted on Amazon Web
        Services, which processes your IP address to deliver pages. We do not keep access logs.
      </p>

      <h2>moose</h2>
      <p>
        moose lets an AI assistant or other app work with accounts you connect, such as Google,
        Microsoft or Proton. You choose which accounts to connect.
      </p>
      <h3>What it accesses</h3>
      <p>Depending on what you connect and permit, moose can:</p>
      <ul>
        <li>read, search and draft email, and send it after you approve;</li>
        <li>
          read calendars and create, change or delete events. Changes to events with other attendees
          need your approval, and answering an invitation notifies its organizer;
        </li>
        <li>read files shared with it in Google Drive.</li>
      </ul>
      <p>
        Google's sign-in may ask for email and calendar access together. You can untick either one.
        If you untick email, or the account has no Gmail, moose connects only the calendar. If you
        allow email on an account with no Gmail, the saved sign-in includes that permission, but
        moose does not use it.
      </p>
      <h3>Who receives it</h3>
      <p>
        moose returns the requested content to the assistant or app that you signed in. That app,
        and any AI provider behind it, handles the content under its own privacy policy. moose also
        exchanges data with the account provider to do what you asked, and runs on hosting the
        operator chose.
      </p>
      <h3>What it keeps</h3>
      <p>
        moose does not keep a copy of your mailbox, calendars or files. With its standard settings,
        the operator's copy of moose stores:
      </p>
      <ul>
        <li>
          connected account details and settings, including encrypted sign-in credentials;
        </li>
        <li>
          contact addresses and the trust level you gave them;
        </li>
        <li>
          the encrypted content of approval requests, such as an email you were asked to approve,
          for 90 days, and a record of the decision for one year. An operator can raise these to one
          year and two years;
        </li>
        <li>an activity log without message bodies, which can include recipients, for 90 days;</li>
        <li>attachments you ask it to fetch, for about an hour.</li>
      </ul>
      <p>
        Expired records can take a few days to disappear. Database backups
        hold account details, contacts and the activity log for up to 35 days. Approval requests and
        attachments are not in those backups.
      </p>
      <h3>Google user data</h3>
      <p>
        moose is built to use data from Google APIs only for the features you ask for. Its use and
        transfer of information received from Google APIs will adhere to the{" "}
        <a href={GOOGLE_POLICY_URL}>Google API Services User Data Policy</a>, including the Limited
        Use requirements. Those requirements bar selling the data, using it for advertising, and
        using it to train general AI models. Every operator who connects moose to Google must follow
        them. Change Fabric cannot see how an independent operator runs their copy, so connect your
        account only to one you trust.
      </p>
      <h3>Disconnecting and deleting</h3>
      <p>
        Disconnecting an account in moose deletes its active stored credentials. Encrypted copies can
        remain in backups for up to 35 days, so also remove access
        at the provider, for example in your{" "}
        <a href="https://myaccount.google.com/connections">Google Account connections</a>. To have
        other stored records deleted, ask the operator of the copy you use.
      </p>

      <h2>The Change Fabric toolkit</h2>
      <p>
        The toolkit runs on your computer. Session telemetry is off unless you turn it on and add a
        key for our service. When it is on, it sends us the full transcript of each coding session,
        along with the project folder, repository, branch, computer name and, for a registered
        team, your contributor name. Transcripts can contain anything that appeared in the session.
        We use them to operate the service and to find leaked secrets. They expire after 90 days,
        and backup versions can last up to 90 days more.
      </p>
      <p>
        Some toolkit features send content to other services, such as an AI provider, using keys you
        supply. Those services handle it under their own policies.
      </p>

      <h2>Changes and contact</h2>
      <p>
        We will update this page and its effective date when our practices change. For questions
        about data in a copy of moose, contact its operator. For questions about this policy:
      </p>
      <Contact />
    </LegalPage>
  );
}

export function Terms() {
  return (
    <LegalPage
      title="Terms of service"
      lede="These terms cover changefabric.org and the open source projects Change Fabric publishes, including moose."
    >
      <h2>The software</h2>
      <p>
        Each project is open source under the license in its repository, and that license governs
        your use of the code. If these terms conflict with it, the license wins. moose is available
        under the <a href="https://github.com/change-fabric/moose/blob/main/LICENSE">MIT License</a>.
      </p>

      <h2>Copies of moose run by others</h2>
      <p>
        Anyone can run moose. The person or organization running a copy is its operator, and is
        responsible for running it, for who can use it, for the data in it, and for telling its
        users who they are and how to reach them. Change Fabric does
        not run, monitor or support those copies, and is not a party to an operator's arrangement
        with its users. An operator may link to these terms for an unmodified copy of moose.
      </p>

      <h2>Using it responsibly</h2>
      <ul>
        <li>Connect only accounts you own or are authorized to use.</li>
        <li>Follow the law and the terms of the services you connect.</li>
        <li>
          Review what you approve. AI assistants make mistakes, and you are responsible for
          messages and changes you approve or allow an assistant to make.
        </li>
        <li>Do not use the software to send spam or to access data without permission.</li>
      </ul>

      <h2>No warranty</h2>
      <p>
        The website and software are provided as is, without warranties of any kind. To the extent
        the law allows, Change Fabric and its contributors are not liable for damages from using
        them.
      </p>

      <h2>Privacy, changes and contact</h2>
      <p>
        The <a href="/privacy">privacy policy</a> explains how data is handled. We may update these
        terms, and will change the effective date when we do. For questions:
      </p>
      <Contact />
    </LegalPage>
  );
}
